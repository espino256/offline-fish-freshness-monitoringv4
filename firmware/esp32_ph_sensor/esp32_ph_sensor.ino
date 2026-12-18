  /* AquaSense V3.5 - ESP32 DevKit V1 / Arduino-ESP32 3.x / ArduinoJson 7.x
    Calibration and simulation never publish; explicit SENSORTEST mode writes only /sensor_tests. START arms
    automatic experimental fish telemetry after both buffer repeatability checks. FISH stays local-only; LIVE is compatible.
    Existing Firebase RTDB schema is unchanged. No public database access.
  */
  #include <Arduino.h>
  #include <Preferences.h>
  #include <WiFi.h>
  #include <WiFiClientSecure.h>
  #include <BLEDevice.h>
  #include <BLEServer.h>
  #include <BLEUtils.h>
  #include <BLE2902.h>
  #include <esp_system.h>
  #include <esp_heap_caps.h>
  #include <HTTPClient.h>
  #include <ArduinoJson.h>
  #include <math.h>
  #include <time.h>
  #include <ctype.h>
  #include <string.h>
  #include <stdlib.h>
  #include "secrets.h"
  #include "firebase_roots.h"
  #include "publishing_mode.h"
  #include "freshness_led.h"

  constexpr int PH_PIN=34, LED_GREEN=27, LED_YELLOW=25, LED_RED=26;
  constexpr int SAMPLE_COUNT=51, TRIM_COUNT=10, WINDOW_SIZE=10;
  constexpr float MIN_VOLTAGE=150.0f, MAX_VOLTAGE=3100.0f;
  constexpr float MAX_WINDOW_SPREAD=10.0f, MAX_SAMPLE_SPREAD=60.0f, MAX_RAW_SPREAD=150.0f;
  constexpr float VERIFY_TOLERANCE=0.10f;
  constexpr uint32_t WIFI_RETRY_MS=15000, AUTH_RETRY_MS=30000, AUTH_RETRY_MAX_MS=300000;
  constexpr uint32_t LIVE_INTERVAL_MS=5000, PUBLISH_RETRY_MAX_MS=60000;
  constexpr uint32_t BLE_NOTIFY_INTERVAL_MS=5000;
  constexpr uint32_t MAX_SAMPLE_GAP_MS=4000;
  constexpr time_t VERIFY_VALIDITY_SEC=30UL*24UL*60UL*60UL;
  constexpr time_t MIN_CLOCK=1735689600; // 2025-01-01; TLS also checks certificate validity.
  const char* AUTH_ENDPOINT="https://identitytoolkit.googleapis.com/v1/accounts:signInWithPassword?key=";
  const char* AUTH_HOST="identitytoolkit.googleapis.com";
  const char* DATABASE_HOST="fish-freshness-monitor-default-rtdb.asia-southeast1.firebasedatabase.app";
  const char* EXPECTED_DB="https://fish-freshness-monitor-default-rtdb.asia-southeast1.firebasedatabase.app";
  constexpr char BLE_DEVICE_NAME[]="AQUASENSE_ESP32";
  constexpr char BLE_SERVICE_UUID[]="8d53dc1d-1db7-4cd3-868b-8a527460aa84";
  constexpr char BLE_PH_CHARACTERISTIC_UUID[]="5a87b4ef-3bfa-4a1c-9a3d-3d6b2f3a7201";
  // Write-only command channel for safe LED diagnostics and STATUS.
  constexpr char BLE_COMMAND_CHARACTERISTIC_UUID[]="7f4a2c10-6b2d-4f3a-9c81-2e5b7a0d1f44";

  // Exact V2.1 NVS binary layout and key. Never erase all flash.
  struct CalibrationData { uint32_t version; float voltage7; float voltage4; };
  struct VerificationData {
    uint32_t version;
    float voltage7;
    float voltage4;
    bool verified7;
    bool verified4;
    time_t verifiedAt7;
    time_t verifiedAt4;
  };
  static_assert(sizeof(CalibrationData)==12, "Unexpected V2.1 calibration layout");
  bool validCalibration(const CalibrationData &c);
  Preferences preferences;
  CalibrationData calibration={21,NAN,NAN};
  bool storageReady=false, calibrated=false, verified7=false, verified4=false;
  bool verificationRestorePending=false;
  bool verificationExpired7=false, verificationExpired4=false;
  bool verificationFailed7=false, verificationFailed4=false;
  time_t verifiedAt7=0, verifiedAt4=0;
  float pending7=NAN, pending4=NAN;
  float voltageWindow[WINDOW_SIZE];
  float adcWindow[WINDOW_SIZE];
  bool qualityWindow[WINDOW_SIZE];
  int windowIndex=0, windowCount=0;
  float filteredVoltage=NAN, filteredADC=NAN, windowSpread=NAN, sampleSpread=NAN, rawSpread=NAN;
  float currentPH=NAN;
  bool validVoltage=false, stableReading=false, saveRequested=false;
  PhPublishingMode monitoring;
  const char* testMedium="WATER";
  const char* freshnessStatus="INCONCLUSIVE";
  uint32_t lastBatchEnd=0, lastPublish=0, lastAuthAttempt=0, lastWiFiAttempt=0;
  uint32_t tokenIssued=0, tokenLifetime=0, tokenRefreshAfter=0;
  uint32_t authRetryMs=AUTH_RETRY_MS, publishRetryMs=LIVE_INTERVAL_MS, publishFailures=0;
  uint32_t wifiRetryMs=WIFI_RETRY_MS;
  uint32_t wifiRetryAt=0;
  String authenticatedUid=DEVICE_UID;
  bool authAttempted=false, wifiWasConnected=false, configOK=false;
  bool networkRequestInProgress=false;
  BLEServer* bleServer=nullptr;
  BLECharacteristic* blePhCharacteristic=nullptr;
  BLECharacteristic* bleCommandCharacteristic=nullptr;
  // Only non-publishing diagnostic commands are accepted over BLE.
  // Cloud/publishing and calibration commands remain Serial-only.
  portMUX_TYPE bleCommandMux = portMUX_INITIALIZER_UNLOCKED;
  char pendingBleCommand[20] = {0};
  bool bleCommandPending = false;
  bool bleClientConnected=false, bleWasEligible=false;
  uint32_t bleBootId=0, bleSequence=0, lastBleNotify=0;
  String idToken;
  String lastPublishSuspension;
  String commandBuffer;
  bool commandOverflow=false;

  void allLEDsOff(){
    digitalWrite(LED_GREEN,LOW); digitalWrite(LED_YELLOW,LOW); digitalWrite(LED_RED,LOW);
  }
  bool clockReady();
  void setBleUnavailable(const char* reason);
  class AquaSenseBleServerCallbacks final : public BLEServerCallbacks {
    void onConnect(BLEServer*) override {
      bleClientConnected=true;
      setBleUnavailable("awaiting_fresh_notification");
      Serial.println("BLE client connected; pH notifications enabled when a verified fish reading is ready.");
    }
    void onDisconnect(BLEServer*) override {
      bleClientConnected=false;
      Serial.println("BLE client disconnected; advertising resumed.");
      if(bleServer) bleServer->startAdvertising();
    }
  };
  class AquaSenseBleCommandCallbacks final : public BLECharacteristicCallbacks {
    void onWrite(BLECharacteristic* characteristic) override {
      // Arduino-ESP32 BLECharacteristic::getValue() returns Arduino String
      // on this core version (not std::string).
      String value = characteristic->getValue();
      value.trim();
      if (value.length() == 0 || value.length() >= sizeof(pendingBleCommand)) return;
      char command[20] = {0};
      for (size_t i = 0; i < value.length(); ++i) {
        unsigned char c = static_cast<unsigned char>(value[i]);
        command[i] = static_cast<char>(toupper(c));
      }
      // Intentionally restrict BLE writes to safe local diagnostics.
      if (strcmp(command, "TESTLED") != 0 &&
          strcmp(command, "TESTPH") != 0 &&
          strcmp(command, "STATUS") != 0) {
        return;
      }
      portENTER_CRITICAL(&bleCommandMux);
      strncpy(pendingBleCommand, command, sizeof(pendingBleCommand) - 1);
      pendingBleCommand[sizeof(pendingBleCommand) - 1] = '\0';
      bleCommandPending = true;
      portEXIT_CRITICAL(&bleCommandMux);
    }
  };

  void setBleUnavailable(const char* reason){
    bleWasEligible=false;
    if(!blePhCharacteristic) return;
    JsonDocument record;
    record["deviceId"]=BLE_DEVICE_NAME;
    record["status"]="unavailable";
    record["reason"]=reason;
    record["timestamp"]=clockReady()?uint64_t(time(nullptr))*1000ULL:0ULL;
    String payload; serializeJson(record,payload);
    blePhCharacteristic->setValue(payload.c_str());
    if(bleClientConnected) blePhCharacteristic->notify();
  }
  void startBle(){
    bleBootId=esp_random();
    BLEDevice::init(BLE_DEVICE_NAME);
    bleServer=BLEDevice::createServer();
    bleServer->setCallbacks(new AquaSenseBleServerCallbacks());
    BLEService* service=bleServer->createService(BLE_SERVICE_UUID);
    blePhCharacteristic=service->createCharacteristic(
      BLE_PH_CHARACTERISTIC_UUID,
      BLECharacteristic::PROPERTY_READ|BLECharacteristic::PROPERTY_NOTIFY);
    blePhCharacteristic->addDescriptor(new BLE2902());
    bleCommandCharacteristic = service->createCharacteristic(
      BLE_COMMAND_CHARACTERISTIC_UUID,
      BLECharacteristic::PROPERTY_WRITE | BLECharacteristic::PROPERTY_WRITE_NR);
    bleCommandCharacteristic->setCallbacks(new AquaSenseBleCommandCallbacks());
    setBleUnavailable("waiting_for_verified_stable_fish_reading");
    service->start();
    BLEAdvertising* advertising=BLEDevice::getAdvertising();
    advertising->addServiceUUID(BLE_SERVICE_UUID);
    advertising->setScanResponse(true);
    BLEDevice::startAdvertising();
    Serial.printf("BLE ready: name=%s service=%s characteristic=%s\n",
      BLE_DEVICE_NAME,BLE_SERVICE_UUID,BLE_PH_CHARACTERISTIC_UUID);
  }
  void setLEDs(const char* status){
    digitalWrite(LED_GREEN,strcmp(status,"FRESH")==0?HIGH:LOW);
    digitalWrite(LED_YELLOW,strcmp(status,"MODERATE")==0?HIGH:LOW);
    digitalWrite(LED_RED,strcmp(status,"SPOILED")==0?HIGH:LOW);
  }
  void resetWindow(){
    windowIndex=windowCount=0;
    filteredVoltage=filteredADC=windowSpread=sampleSpread=rawSpread=currentPH=NAN;
    stableReading=validVoltage=false;
    freshnessStatus="INCONCLUSIVE";
    lastBatchEnd=0;
    allLEDsOff();
  }
  void stopFish(const char* reason="operation changed mode"){
    bool publishingWasArmed=monitoring.live()||monitoring.diagnostic();
    monitoring.stop(); saveRequested=false;
    if(publishingWasArmed) Serial.printf("PUBLISH MODE OFF: reason=%s\n",reason);
    lastPublishSuspension="";
    publishRetryMs=LIVE_INTERVAL_MS; publishFailures=0;
    freshnessStatus="INCONCLUSIVE";
    allLEDsOff();
    setBleUnavailable("fish_mode_stopped");
  }
  bool validCalibration(const CalibrationData &c){
    return c.version==21 && isfinite(c.voltage7) && isfinite(c.voltage4)
      && c.voltage7>=MIN_VOLTAGE && c.voltage7<=MAX_VOLTAGE
      && c.voltage4>=MIN_VOLTAGE && c.voltage4<=MAX_VOLTAGE
      && c.voltage4-c.voltage7>=300.0f && c.voltage4-c.voltage7<=800.0f;
  }
  void loadCalibration(){
    calibrated=verified7=verified4=false;
    verifiedAt7=verifiedAt4=0;
    verificationRestorePending=false;
    verificationExpired7=verificationExpired4=false;
    verificationFailed7=verificationFailed4=false;
    if(storageReady && preferences.getBytesLength("phcal21")==sizeof(calibration)){
      CalibrationData c;
      if(preferences.getBytes("phcal21",&c,sizeof(c))==sizeof(c) && validCalibration(c)){
        calibration=c; calibrated=true;
        Serial.println("V2.1 CALIBRATION LOADED FROM NVS");
        Serial.printf("pH 7 voltage: %.2f mV | pH 4 voltage: %.2f mV\n",c.voltage7,c.voltage4);
        loadVerifications();
        if(verificationRestorePending) Serial.println("Stored buffer verification will be checked after UTC synchronization.");
        else if(verified7||verified4) Serial.println("Stored buffer verification restored only when it matches this calibration and is within validity.");
        Serial.println("Repeat VERIFY7 and VERIFY4 before START or FISH/LIVE."); return;
      }
    }
    Serial.println("No valid saved V2.1 calibration. Run CAL7 then CAL4.");
  }
  bool verificationUsable(time_t when){
    time_t nowUtc=time(nullptr);
    return clockReady() && when>=MIN_CLOCK && nowUtc>=when
      && nowUtc-when<=VERIFY_VALIDITY_SEC;
  }
  void invalidateVerifications(bool persist=true){
    verified7=verified4=false;
    verifiedAt7=verifiedAt4=0;
    verificationRestorePending=false;
    verificationExpired7=verificationExpired4=false;
    verificationFailed7=verificationFailed4=false;
    if(persist && storageReady && preferences.isKey("phverify21")
      && !preferences.remove("phverify21"))
      Serial.println("Unable to remove invalidated buffer verification from NVS.");
  }
  void invalidateVerification(int target){
    if(target==7){
      verified7=false; verifiedAt7=0;
      verificationExpired7=false; verificationFailed7=true;
    }else if(target==4){
      verified4=false; verifiedAt4=0;
      verificationExpired4=false; verificationFailed4=true;
    }
    saveVerifications();
  }
  void loadVerifications(){
    if(!clockReady()){
      verificationRestorePending=true;
      return;
    }
    verified7=verified4=false;
    verifiedAt7=verifiedAt4=0;
    verificationExpired7=verificationExpired4=false;
    verificationFailed7=verificationFailed4=false;
    verificationRestorePending=false;
    if(!storageReady || !calibrated) return;
    if(preferences.getBytesLength("phverify21")!=sizeof(VerificationData)){
      Serial.println("Stored buffer verification unavailable or corrupt; physical checks required.");
      return;
    }
    VerificationData v;
    if(preferences.getBytes("phverify21",&v,sizeof(v))!=sizeof(v)){
      Serial.println("Stored buffer verification read failed; physical checks required.");
      return;
    }
    if(v.version!=calibration.version || v.voltage7!=calibration.voltage7
      || v.voltage4!=calibration.voltage4){
      Serial.println("Stored verification does not match the saved calibration.");
      return;
    }
    verifiedAt7=v.verifiedAt7;
    verifiedAt4=v.verifiedAt4;
    verified7=v.verified7 && verificationUsable(verifiedAt7);
    verified4=v.verified4 && verificationUsable(verifiedAt4);
    verificationExpired7=v.verified7 && !verified7;
    verificationExpired4=v.verified4 && !verified4;
    if((v.verified7&&!verified7)||(v.verified4&&!verified4))
      Serial.println("Stored buffer verification expired or has an invalid timestamp; repeat that physical check.");
  }
  void saveVerifications(){
    if(!storageReady || !calibrated) return;
    VerificationData v={calibration.version,calibration.voltage7,calibration.voltage4,
      verified7,verified4,
      verified7?verifiedAt7:0,
      verified4?verifiedAt4:0};
    if(preferences.putBytes("phverify21",&v,sizeof(v))!=sizeof(v)){
      Serial.println("Verification persistence failed; repeat physical buffer checks after restart.");
      return;
    }
    VerificationData stored;
    if(preferences.getBytes("phverify21",&stored,sizeof(stored))!=sizeof(stored)
      || stored.version!=v.version || stored.voltage7!=v.voltage7
      || stored.voltage4!=v.voltage4 || stored.verified7!=v.verified7
      || stored.verified4!=v.verified4 || stored.verifiedAt7!=v.verifiedAt7
      || stored.verifiedAt4!=v.verifiedAt4){
      Serial.println("Verification NVS read-back mismatch; stored state is not trusted.");
      return;
    }
    if((verified7&&!verifiedAt7)||(verified4&&!verifiedAt4))
      Serial.println("Verification passed in this session but UTC was unavailable; it cannot be restored after restart.");
  }
  bool verification7Ready(){
    return verified7 && verificationUsable(verifiedAt7);
  }
  bool verification4Ready(){
    return verified4 && verificationUsable(verifiedAt4);
  }
  void expireVerifications(){
    if(!clockReady()) return;
    bool changed=false;
    if(verified7&&!verificationUsable(verifiedAt7)){
      verified7=false; verificationExpired7=true; changed=true;
      Serial.println("VERIFY7 expired or timestamp invalid; repeat physical pH 7 verification.");
    }
    if(verified4&&!verificationUsable(verifiedAt4)){
      verified4=false; verificationExpired4=true; changed=true;
      Serial.println("VERIFY4 expired or timestamp invalid; repeat physical pH 4 verification.");
    }
    if(changed) saveVerifications();
  }
  bool verificationReady(){
    if(verificationRestorePending&&clockReady()) loadVerifications();
    expireVerifications();
    return verification7Ready() && verification4Ready();
  }
  bool calibrationReady(){
    return calibrated && validCalibration(calibration) && !isfinite(pending7);
  }
  bool authenticatedUidMatches(){
    return authenticatedUid==String(DEVICE_UID);
  }
  bool firebaseAuthReady(){
    return tokenReady() && authenticatedUidMatches();
  }
  bool cloudTransportReady(){
    return configOK && WiFi.status()==WL_CONNECTED && clockReady()
      && firebaseAuthReady();
  }
  bool stableNow(){
    return stableReading && validVoltage && lastBatchEnd && uint32_t(millis()-lastBatchEnd)<MAX_SAMPLE_GAP_MS;
  }
  void captureCalibration(int point){
    stopFish("calibration capture");
    if(!stableNow()){ Serial.println("CAL FAILED: reading not stable or too old."); return; }
    if(point==7){
      pending7=filteredVoltage; pending4=NAN;
      Serial.printf("CAL7 captured: %.2f mV\n",pending7);
      Serial.println("Rinse probe, use pH 4 buffer, NEW, wait for STABLE, CAL4. Existing saved calibration and verification remain active until CAL4 is saved.");
      resetWindow(); return;
    }
    if(!isfinite(pending7)){ Serial.println("Run CAL7 first."); return; }
    pending4=filteredVoltage;
    CalibrationData candidate={21,pending7,pending4};
    if(!validCalibration(candidate)){ Serial.println("CAL FAILED: implausible voltage difference."); return; }
    if(!storageReady || preferences.putBytes("phcal21",&candidate,sizeof(candidate))!=sizeof(candidate)){
      Serial.println("CAL FAILED: NVS write failed."); return;
    }
    CalibrationData check;
    if(preferences.getBytes("phcal21",&check,sizeof(check))!=sizeof(check) || !validCalibration(check)
      || check.voltage7!=candidate.voltage7 || check.voltage4!=candidate.voltage4){
      Serial.println("CAL FAILED: NVS read-back failed."); return;
    }
    calibration=check; calibrated=true; verified7=verified4=false;
    invalidateVerifications();
    pending7=pending4=NAN;
    Serial.println("CALIBRATION SAVED!");
    Serial.printf("pH 7: %.2f mV | pH 4: %.2f mV\n",check.voltage7,check.voltage4);
    resetWindow();
  }
  float calculatePH(float mv){
    if(!calibrated || !validCalibration(calibration) || !isfinite(mv)) return NAN;
    float ph=7.0f-3.0f*(mv-calibration.voltage7)/(calibration.voltage4-calibration.voltage7);
    return isfinite(ph)&&ph>=0&&ph<=14 ? ph:NAN;
  }
  void verifyBuffer(int target){
    stopFish("physical verification started");
    if(!clockReady()){
      Serial.println("VERIFY blocked: synchronize UTC before timestamping and saving the physical buffer result.");
      return;
    }
    if(isfinite(pending7)){
      Serial.println("VERIFY blocked: finish CAL4 before verifying the new calibration.");
      return;
    }
    float measured=calculatePH(filteredVoltage);
    bool pass=calibrationReady()&&stableNow()&&isfinite(measured)&&fabsf(measured-target)<=VERIFY_TOLERANCE;
    time_t verifiedAt=clockReady()?time(nullptr):0;
    if(target==7){
      verified7=pass; verifiedAt7=pass?verifiedAt:0;
      verificationExpired7=false; verificationFailed7=!pass;
    }
    else if(target==4){
      verified4=pass; verifiedAt4=pass?verifiedAt:0;
      verificationExpired4=false; verificationFailed4=!pass;
    }
    else { Serial.println("VERIFY FAILED: unsupported buffer target."); return; }
    if(!pass) invalidateVerification(target);
    else saveVerifications();
    Serial.printf("Expected pH: %d\n",target);
    if(stableNow()&&isfinite(measured)) Serial.printf("Measured pH: %.3f\n",measured); else Serial.println("Measured pH: N/A");
    Serial.printf("Verification: %s\n",pass?"PASSED":"FAILED");
    if(verified7&&verified4) Serial.println("Both buffer checks passed. Move to the actual fish specimen before START; FISH remains local-only.");
    resetWindow();
  }
  void resetCalibration(){
    stopFish("calibration reset"); calibrated=verified7=verified4=false; pending7=pending4=NAN;
    invalidateVerifications();
    calibration={21,NAN,NAN}; resetWindow();
    if(!storageReady || (preferences.isKey("phcal21")&&!preferences.remove("phcal21"))){
      Serial.println("ERROR: NVS erase not verified."); return;
    }
    Serial.println("Saved calibration cleared.");
  }

  // Separate raw ADC conversions are paired with calibrated millivolt conversions.
  // adcRaw is the actual trimmed average of raw ADC conversions, not inferred from voltage.
  void updateSensor(){
    if(lastBatchEnd && uint32_t(millis()-lastBatchEnd)>MAX_SAMPLE_GAP_MS) resetWindow();
    uint32_t mv[SAMPLE_COUNT]; int raw[SAMPLE_COUNT];
    bool allRawValid=true;
    for(int i=0;i<SAMPLE_COUNT;i++){
      raw[i]=analogRead(PH_PIN);
      mv[i]=analogReadMilliVolts(PH_PIN);
      if(raw[i]<=0 || raw[i]>=4095) allRawValid=false;
      delay(20);
    }
    // Sort each series independently for trimmed means.
    for(int i=0;i<SAMPLE_COUNT-1;i++) for(int j=i+1;j<SAMPLE_COUNT;j++){
      if(mv[j]<mv[i]){ uint32_t t=mv[i]; mv[i]=mv[j]; mv[j]=t; }
      if(raw[j]<raw[i]){ int t=raw[i]; raw[i]=raw[j]; raw[j]=t; }
    }
    float sumMV=0,sumADC=0;
    for(int i=TRIM_COUNT;i<SAMPLE_COUNT-TRIM_COUNT;i++){ sumMV+=mv[i]; sumADC+=raw[i]; }
    const int retained=SAMPLE_COUNT-2*TRIM_COUNT;
    float latest=sumMV/retained, adc=sumADC/retained;
    float batchRaw=static_cast<float>(raw[SAMPLE_COUNT-1]-raw[0]);
    float batchNoise=static_cast<float>(mv[SAMPLE_COUNT-TRIM_COUNT-1]-mv[TRIM_COUNT]);
    if(!allRawValid || !isfinite(latest) || latest<MIN_VOLTAGE || latest>MAX_VOLTAGE){
      resetWindow(); Serial.printf("INVALID ADC/voltage: %.2f mV | ADC %.1f\n",latest,adc); return;
    }
    validVoltage=true; rawSpread=batchRaw; sampleSpread=batchNoise;
    voltageWindow[windowIndex]=latest; adcWindow[windowIndex]=adc;
    qualityWindow[windowIndex]=batchNoise<=MAX_SAMPLE_SPREAD && batchRaw<=MAX_RAW_SPREAD;
    windowIndex=(windowIndex+1)%WINDOW_SIZE;
    if(windowCount<WINDOW_SIZE) windowCount++;
    float total=0,totalADC=0,lo=voltageWindow[0],hi=voltageWindow[0]; bool good=true;
    for(int i=0;i<windowCount;i++){
      float v=voltageWindow[i]; total+=v; totalADC+=adcWindow[i];
      if(v<lo) lo=v; if(v>hi) hi=v; if(!qualityWindow[i]) good=false;
    }
    filteredVoltage=total/windowCount; filteredADC=totalADC/windowCount;
    windowSpread=hi-lo;
    stableReading=windowCount==WINDOW_SIZE && windowSpread<=MAX_WINDOW_SPREAD && good;
    currentPH=stableReading?calculatePH(filteredVoltage):NAN;
    lastBatchEnd=millis();
  }
  const char* classifyFreshness(float ph){
    if(!monitoring.fish() || !calibrationReady() || !verificationReady()
      || !validVoltage || !stableReading || !isfinite(ph)
      || ph<4.0f || ph>7.0f) return "INCONCLUSIVE";
    // The local experimental indicator is transport-independent; the pH 4-7
    // guard prevents this two-point calibration from classifying extrapolated readings.
    return experimentalFreshnessLED(ph);
  }
  void testLEDs(bool simulated){
    stopFish("LED test started");
    Serial.println(simulated?"SIMULATED LED DEMO - NOT FISH MEASUREMENTS":"PHYSICAL LED TEST");
    const char* states[]={"FRESH","MODERATE","SPOILED"};
    const char* labels[]={"6.35 -> FRESH","6.75 -> MODERATE","7.50 -> SPOILED WARNING (SIMULATED)"};
    for(int i=0;i<3;i++){ Serial.println(simulated?labels[i]:states[i]); setLEDs(states[i]); delay(2000); allLEDsOff(); delay(300); }
    Serial.println("INCONCLUSIVE / ALL OFF. TEST COMPLETE. No database writes.");
    resetWindow();
  }

  // Network layer: HTTPS with public CA roots and hostname verification.
  // Never print full URL, password, token or raw authentication response.
  bool placeholder(const char* v){ return !v || !*v || strncmp(v,"YOUR_",5)==0; }
  bool validConfig(){
    if(placeholder(WIFI_SSID)||placeholder(FIREBASE_API_KEY)||placeholder(DEVICE_EMAIL)||placeholder(DEVICE_PASSWORD)||placeholder(DEVICE_UID)) return false;
    if(strncmp(WIFI_PASSWORD,"YOUR_",5)==0) return false;
    if(strcmp(FIREBASE_DATABASE_URL,EXPECTED_DB)!=0) return false;
    for(const char* p=DEVICE_UID;*p;p++) if(!isalnum((unsigned char)*p)&&*p!='_'&&*p!='-') return false;
    return true;
  }
  void clearToken(){ idToken=""; tokenIssued=tokenLifetime=tokenRefreshAfter=0; }
  bool clockReady(){ return time(nullptr)>=MIN_CLOCK; }
  bool tokenReady(){
    return idToken.length()>0 && tokenLifetime>0 && uint32_t(millis()-tokenIssued)<tokenLifetime;
  }
  bool tokenRefreshDue(){
    return idToken.length()>0 && tokenRefreshAfter>0
      && uint32_t(millis()-tokenIssued)>=tokenRefreshAfter;
  }
  String firebaseRequestUrl(const String &path){
    String url=String(FIREBASE_DATABASE_URL)+path;
    url+="?auth="; url+=idToken; url+="&print=silent";
    return url;
  }
  void startWiFi(){
    if(!configOK) return;
    WiFi.mode(WIFI_STA); WiFi.setAutoReconnect(true);
    WiFi.persistent(false);
    WiFi.begin(WIFI_SSID,WIFI_PASSWORD);
    lastWiFiAttempt=millis();
    wifiRetryAt=millis()+WIFI_RETRY_MS;
    wifiRetryMs=WIFI_RETRY_MS;
    Serial.println("Wi-Fi connecting...");
  }
  String sanitizeResponseBody(String body,const String* token){
    if(token && token->length()>0) body.replace(*token,"[redacted]");
    String safe;
    safe.reserve(240);
    for(size_t i=0;i<body.length() && safe.length()<220;i++){
      unsigned char c=(unsigned char)body[i];
      if(c>=32 && c<127) safe+=(char)c;
      else if(c=='\n' || c=='\r' || c=='\t') safe+=' ';
    }
    if(body.length()>safe.length() && safe.length()>=220) safe+="...";
    return safe;
  }
  void printHeap(const char* label){
    Serial.printf("%s heapFree=%u heapLargest=%u\n",label,
      (unsigned)ESP.getFreeHeap(),
      (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_8BIT));
  }
  // HTTPClient -1 means its connect() returned false. On core 3.3.12 that
  // connect includes hostname resolution and the secure-client TLS handshake.
  int httpsRequest(const String &url,const char* method,const String &payload,
      String &response,const char* host,const char* path){
    response="";
    if(networkRequestInProgress){
      Serial.println("HTTPS request rejected: another request is already active.");
      return -102;
    }
    networkRequestInProgress=true;
    if(WiFi.status()!=WL_CONNECTED || !clockReady() || !url.startsWith("https://")){
      Serial.printf("HTTPS blocked: Wi-Fi status=%d UTC=%s HTTPS=%s\n",
        (int)WiFi.status(),clockReady()?"READY":"WAITING",
        url.startsWith("https://")?"YES":"NO");
      networkRequestInProgress=false;
      return -100;
    }
    IPAddress resolved;
    int dnsResult=WiFi.hostByName(host,resolved);
    Serial.printf("HTTPS %s host=%s path=%s wifi=%d DNS=%s",
      method,host,path,(int)WiFi.status(),
      dnsResult==1?resolved.toString().c_str():"FAILED");
    Serial.println();
    if(dnsResult!=1){
      Serial.println("Transport stage: DNS resolution failed.");
      networkRequestInProgress=false;
      return -103;
    }

    printHeap("Before HTTPS");
    WiFiClientSecure client;
    client.setCACert(AQUASENSE_ROOT_CA);
    client.setHandshakeTimeout(15);
    HTTPClient http;
    http.setConnectTimeout(15000);
    http.setTimeout(10000);
    http.setReuse(false);
    http.setFollowRedirects(HTTPC_DISABLE_FOLLOW_REDIRECTS);
    if(!http.begin(client,url)){
      Serial.printf("HTTPClient begin failed for %s%s\n",host,path);
      http.end();
      networkRequestInProgress=false;
      return -101;
    }
    http.addHeader("Content-Type","application/json");

    int code=http.sendRequest(method,payload);
    if(code<0){
      char tlsError[128]={0};
      int tlsCode=client.lastError(tlsError,sizeof(tlsError));
      Serial.printf("Transport failure: HTTPClient=%d (%s), TLS lastError=%d (%s)\n",
        code,HTTPClient::errorToString(code).c_str(),tlsCode,tlsError);
      WiFiClient tcpProbe;
      bool tcpConnected=tcpProbe.connect(resolved,443,5000);
      tcpProbe.stop();
      Serial.printf("Transport probe: TCP %s:%u %s\n",resolved.toString().c_str(),443,
        tcpConnected?"CONNECTED":"FAILED");
      printHeap("After HTTPS failure");
    }else{
      Serial.printf("HTTPS response: HTTP %d host=%s path=%s\n",code,host,path);
    }

    if(code==200 && strcmp(method,"POST")==0 && strcmp(host,AUTH_HOST)==0){
      response=http.getString();
    }else if(code>=400){
      String errorBody=http.getString();
      String safeBody=sanitizeResponseBody(errorBody,idToken.length()?&idToken:nullptr);
      Serial.printf("HTTP response body (sanitized): %s\n",safeBody.c_str());
      if(code==401) Serial.println("HTTP classification: authentication rejected (401).");
      else if(code==403) Serial.println("HTTP classification: permission/rules rejected (403).");
      else if(code==400) Serial.println("HTTP classification: request or Firebase data validation rejected (400).");
      else if(code>=500) Serial.println("HTTP classification: Firebase/server failure.");
    }
    http.end();
    client.stop();
    networkRequestInProgress=false;
    printHeap("After HTTPS cleanup");
    return code;
  }
  bool signIn(){
    authAttempted=true; lastAuthAttempt=millis();
    JsonDocument request;
    request["email"]=DEVICE_EMAIL; request["password"]=DEVICE_PASSWORD; request["returnSecureToken"]=true;
    String body,response; serializeJson(request,body);
    int code=httpsRequest(String(AUTH_ENDPOINT)+FIREBASE_API_KEY,"POST",body,response,
      AUTH_HOST,"/v1/accounts:signInWithPassword");
    body=""; request.clear();
    if(code!=200){ Serial.printf("Firebase AUTH failed: HTTP/transport %d\n",code); return false; }
    JsonDocument result;
    if(deserializeJson(result,response)){ Serial.println("Firebase AUTH response parse failed."); return false; }
    const char* uid=result["localId"]|"";
    const char* token=result["idToken"]|"";
    const char* expires=result["expiresIn"]|"0";
    unsigned long seconds=strtoul(expires,nullptr,10);
    if(strcmp(uid,DEVICE_UID)!=0){ clearToken(); Serial.println("AUTH FAILED: signed-in UID differs from DEVICE_UID; publishing remains suspended."); return false; }
    if(strlen(token)<20 || seconds<120 || seconds>86400){ Serial.println("AUTH FAILED: invalid token response."); return false; }
    authenticatedUid=String(uid);
    idToken=token; tokenIssued=millis();
    tokenLifetime=seconds*1000UL;
    tokenRefreshAfter=(seconds>300?seconds-300:seconds*3/4)*1000UL;
    Serial.println("Firebase AUTH OK - device UID matched. No database write yet.");
    return true;
  }
  void serviceNetwork(){
    if(!configOK) return;
    if(WiFi.status()!=WL_CONNECTED){
      if(wifiWasConnected){
        wifiWasConnected=false; monitoring.transportLost(); saveRequested=false; resetWindow();
        lastPublishSuspension="";
        Serial.println("Wi-Fi disconnected; publishing suspended. Operator mode, valid ID token, and buffer verification retained; fresh samples required after reconnect.");
      }
      if(uint32_t(millis()-lastWiFiAttempt)>=wifiRetryMs){
        lastWiFiAttempt=millis();
        if(WiFi.status()!=WL_IDLE_STATUS){
          WiFi.disconnect(false,false);
          delay(50);
        }
        WiFi.begin(WIFI_SSID,WIFI_PASSWORD);
        wifiRetryMs=min(wifiRetryMs*2,60000UL);
        Serial.println("Wi-Fi reconnect attempt; controlled backoff active.");
      }
      return;
    }
    if(!wifiWasConnected){
      wifiWasConnected=true; authAttempted=false;
      wifiRetryMs=WIFI_RETRY_MS;
      authRetryMs=AUTH_RETRY_MS;
      wifiRetryAt=0;
      lastPublish=millis()-publishRetryMs;
      configTime(0,0,"time.google.com","pool.ntp.org");
      Serial.println("Wi-Fi CONNECTED; waiting for UTC clock/TLS.");
    }
    if(!clockReady()) return;
    if(verificationRestorePending) loadVerifications();
    expireVerifications();
    if((!tokenReady()||tokenRefreshDue())
      && (!authAttempted || uint32_t(millis()-lastAuthAttempt)>=authRetryMs)){
      if(signIn()){
        authRetryMs=AUTH_RETRY_MS;
        lastPublish=millis()-publishRetryMs;
        Serial.println("Firebase authentication recovered; armed publishing may resume when readings are eligible.");
      }else{
        authRetryMs=min(authRetryMs*2,AUTH_RETRY_MAX_MS);
        Serial.printf("Firebase authentication retry scheduled in %lu ms.\n",(unsigned long)authRetryMs);
      }
    }
  }
  bool eligibleReading(){
    return monitoring.fish() && monitoring.live() && calibrationReady()
      && verificationReady() && validVoltage && stableReading
      && isfinite(currentPH) && currentPH>=4.0f && currentPH<=7.0f
      && isfinite(filteredADC) && filteredADC>0 && filteredADC<4095
      && isfinite(filteredVoltage) && filteredVoltage>=MIN_VOLTAGE && filteredVoltage<=MAX_VOLTAGE
      && lastBatchEnd && uint32_t(millis()-lastBatchEnd)<MAX_SAMPLE_GAP_MS;
  }
  bool bleEligibleReading(){
    return monitoring.fish() && calibrationReady() && verificationReady()
      && validVoltage && stableReading && isfinite(currentPH)
      && currentPH>=4.0f && currentPH<=7.0f
      && isfinite(filteredADC) && filteredADC>0 && filteredADC<4095
      && isfinite(filteredVoltage) && filteredVoltage>=MIN_VOLTAGE
      && filteredVoltage<=MAX_VOLTAGE
      && lastBatchEnd && uint32_t(millis()-lastBatchEnd)<MAX_SAMPLE_GAP_MS;
  }
  void notifyBleReading(){
    if(!blePhCharacteristic) return;
    if(!bleEligibleReading()){
      if(bleWasEligible) setBleUnavailable("sensor_reading_not_validated");
      return;
    }
    bleWasEligible=true;
    if(!bleClientConnected || uint32_t(millis()-lastBleNotify)<BLE_NOTIFY_INTERVAL_MS) return;
    JsonDocument record;
    record["deviceId"]=BLE_DEVICE_NAME;
    record["measurementId"]=String(bleBootId,HEX)+"-"+String(++bleSequence);
    record["bootId"]=bleBootId;
    record["sequence"]=bleSequence;
    record["ph"]=currentPH;
    record["status"]="valid";
    record["timestamp"]=clockReady()?uint64_t(time(nullptr))*1000ULL:0ULL;
    String payload; serializeJson(record,payload);
    blePhCharacteristic->setValue(payload.c_str());
    blePhCharacteristic->notify();
    lastBleNotify=millis();
    Serial.printf("BLE pH notification sent: measurement=%lu ph=%.3f timestamp=%s\n",
      (unsigned long)bleSequence,currentPH,clockReady()?"UTC":"phone-reception-time");
  }
  bool writeMeasurement(bool historical){
    serviceSerial(); // Honor STOP received during a previous blocking request.
    if(!monitoring.mayPublishFish(eligibleReading(),cloudTransportReady())) return false;
    JsonDocument record;
    record["deviceId"]=authenticatedUid; record["ph"]=currentPH;
    record["adcRaw"]=filteredADC; record["measuredVoltage"]=filteredVoltage/1000.0f;
    record["stable"]=true; record["mode"]="FISH";
    record["timestamp"][".sv"]="timestamp";
    String payload; serializeJson(record,payload);
    String path;
    if(historical) path="/readings.json";
    else { path="/telemetry/"; path+=authenticatedUid; path+=".json"; }
    String url=firebaseRequestUrl(path);
    // Recheck after parsing commands. One in-flight write can finish after STOP is typed.
    serviceSerial();
    if(!eligibleReading()) return false;
    Serial.printf("Publishing %s path=%s mode=FISH ph=%.3f\n",
      historical?"HISTORY":"TELEMETRY",path.c_str(),currentPH);
    Serial.printf("PUBLISH attempt=%lu path=%s retryIntervalMs=%lu\n",
      (unsigned long)(publishFailures+1),path.c_str(),(unsigned long)publishRetryMs);
    String ignored; int code=httpsRequest(url,historical?"POST":"PUT",payload,ignored,
      DATABASE_HOST,path.c_str());
    bool ok=code==200 || code==204;
    Serial.printf("%s %s | HTTP/transport %d\n",historical?"HISTORY":"TELEMETRY",ok?"OK":"FAILED",code);
    handleDatabaseAuthFailure(code);
    recordPublishResult(ok,historical?"readings":"telemetry");
    if(eligibleReading()) setLEDs(freshnessStatus);
    else if(lastBatchEnd && uint32_t(millis()-lastBatchEnd)>=MAX_SAMPLE_GAP_MS) resetWindow();
    return ok;
  }
  // Dedicated diagnostic snapshot: no fish status or historical record.
  bool testEligible(){
    return monitoring.diagnostic() && !monitoring.fish() && !monitoring.live()
      && calibrationReady() && verificationReady()
      && stableNow() && isfinite(currentPH) && currentPH>=0 && currentPH<=14
      && isfinite(filteredADC) && filteredADC>0 && filteredADC<4095
      && isfinite(filteredVoltage) && filteredVoltage>=MIN_VOLTAGE && filteredVoltage<=MAX_VOLTAGE;
  }
  const char* publishingSuspensionReason(){
    if(!monitoring.live()&&!monitoring.diagnostic()) return nullptr;
    if(!configOK) return "configuration unavailable";
    if(WiFi.status()!=WL_CONNECTED) return "Wi-Fi disconnected";
    if(!clockReady()) return "UTC clock unavailable";
    if(!tokenReady()) return "Firebase ID token unavailable or expired";
    if(!authenticatedUidMatches()) return "authenticated UID mismatch";
    if(!calibrationReady()) return "calibration invalid or recalibration pending";
    if(!verification7Ready()||!verification4Ready()) return "buffer verification missing or expired";
    if(!stableNow()) return "waiting for fresh stable sensor samples";
    if(monitoring.diagnostic()&&!testEligible()) return "diagnostic measurement outside valid sensor bounds";
    if(monitoring.live()&&!eligibleReading()) return "fish measurement outside live publishing eligibility";
    return nullptr;
  }
  void reportPublishingState(){
    const char* reason=publishingSuspensionReason();
    String current=reason?String(reason):String();
    if(current==lastPublishSuspension) return;
    if(reason) Serial.printf("PUBLISH SUSPENDED: %s\n",reason);
    else if(lastPublishSuspension.length()) Serial.println("PUBLISH RESUMED: readiness gates satisfied.");
    lastPublishSuspension=current;
  }
  void recordPublishResult(bool success,const char* destination){
    if(success){
      publishFailures=0; publishRetryMs=LIVE_INTERVAL_MS;
      Serial.printf("PUBLISH confirmed: %s; next eligible update in approximately %lu ms.\n",
        destination,(unsigned long)LIVE_INTERVAL_MS);
      return;
    }
    if(publishFailures<UINT32_MAX) publishFailures++;
    publishRetryMs=min(publishRetryMs*2,PUBLISH_RETRY_MAX_MS);
    Serial.printf("PUBLISH retry attempt=%lu failed; destination=%s nextAttemptInMs=%lu.\n",
      (unsigned long)publishFailures,destination,(unsigned long)publishRetryMs);
  }
  void handleDatabaseAuthFailure(int code){
    if(code==401){
      clearToken(); authAttempted=true; lastAuthAttempt=millis();
      authRetryMs=AUTH_RETRY_MS;
      Serial.println("Firebase rejected the ID token (401); reauthentication scheduled. Publishing intent retained.");
    }else if(code==403){
      Serial.println("Firebase denied the database write (403); token and publishing intent retained. Check device claims and existing RTDB rules.");
    }
  }
  void writeSensorTest(){
    serviceSerial();
    if(!testEligible() || !cloudTransportReady()) return;
    JsonDocument record;
    record["deviceId"]=authenticatedUid;
    record["ph"]=currentPH;
    record["adcRaw"]=filteredADC;
    record["measuredVoltage"]=filteredVoltage/1000.0f;
    record["timestamp"][".sv"]="timestamp";
    record["medium"]=testMedium;
    record["extrapolated"]=currentPH<4.0f || currentPH>7.0f;
    record["stable"]=true;
    record["mode"]="SENSOR_TEST";
    String payload; serializeJson(record,payload);
    String path="/sensor_tests/"; path+=authenticatedUid; path+=".json";
    String url=firebaseRequestUrl(path);
    serviceSerial();
    if(!testEligible()) return;
    allLEDsOff();
    Serial.printf("Publishing SENSOR_TEST path=%s mode=SENSOR_TEST ph=%.3f\n",
      path.c_str(),currentPH);
    Serial.printf("PUBLISH attempt=%lu path=%s retryIntervalMs=%lu\n",
      (unsigned long)(publishFailures+1),path.c_str(),(unsigned long)publishRetryMs);
    String ignored; int code=httpsRequest(url,"PUT",payload,ignored,
      DATABASE_HOST,path.c_str());
    Serial.printf("SENSOR TEST %s | HTTP/transport %d\n",(code==200||code==204)?"OK":"FAILED",code);
    handleDatabaseAuthFailure(code);
    recordPublishResult(code==200||code==204,"sensor_tests");
    if(lastBatchEnd && uint32_t(millis()-lastBatchEnd)>=MAX_SAMPLE_GAP_MS) resetWindow();
  }
  void startSensorTest(const char* medium){
    stopFish("explicit diagnostic medium selection"); resetWindow();
    verificationReady();
    bool calReady=calibrationReady();
    bool v7Ready=verification7Ready();
    bool v4Ready=verification4Ready();
    bool wifiReady=WiFi.status()==WL_CONNECTED;
    bool utcReady=clockReady();
    bool authReady=tokenReady();
    bool uidReady=authenticatedUidMatches();
    Serial.printf("SENSOR TEST readiness: calibration=%s VERIFY7=%s VERIFY4=%s config=%s Wi-Fi=%s UTC=%s AUTH=%s UID=%s stable=%s mode=DIAGNOSTIC\n",
      calReady?"READY":"BLOCKED",v7Ready?"READY":verificationExpired7?"EXPIRED":"PENDING",
      v4Ready?"READY":verificationExpired4?"EXPIRED":"PENDING",
      configOK?"READY":"BLOCKED",wifiReady?"READY":"BLOCKED",utcReady?"READY":"BLOCKED",
      authReady?"READY":"BLOCKED",uidReady?"MATCH":"MISMATCH",
      stableNow()?"STABLE":"WAITING_FOR_FRESH_SAMPLES");
    if(!calReady||!v7Ready||!v4Ready||!configOK){
      Serial.println("SENSOR TEST blocked: resolve calibration, both buffer verifications, and configuration.");
      return;
    }
    testMedium=medium; monitoring.startDiagnostic(true); lastPublish=millis();
    publishRetryMs=LIVE_INTERVAL_MS; publishFailures=0; lastPublishSuspension="";
    Serial.printf("SENSOR TEST armed: %s. Only /sensor_tests; fish records disabled.\n",medium);
    if(!wifiReady||!utcReady||!authReady||!uidReady)
      Serial.println("SENSOR TEST armed; writes are suspended until network, UTC, Firebase authentication, and UID checks are ready.");
  }

  const char* verificationLabel(bool valid,bool expired,bool failed,bool restorePending){
    if(valid) return "PASSED";
    if(expired) return "EXPIRED";
    if(failed) return "FAILED";
    if(restorePending) return "WAITING_FOR_UTC";
    return "PENDING";
  }
  void showStatus(){
    verificationReady();
    bool calReady=calibrationReady();
    bool v7Ready=verification7Ready();
    bool v4Ready=verification4Ready();
    bool wifiReady=WiFi.status()==WL_CONNECTED;
    bool utcReady=clockReady();
    bool authReady=tokenReady();
    bool uidReady=authenticatedUidMatches();
    bool transportReady=cloudTransportReady();
    Serial.println("=== AQUASENSE V3.5 STATUS ===");
    Serial.println("FIRMWARE_ID: AQUASENSE_ESP32_V3.5_AUTO_RECOVERY");
    Serial.printf("NVS: %s | Calibration: %s | Recalibration pending: %s\n",
      storageReady?"READY":"FAILED",calReady?"VALID":"INVALID/REQUIRED",
      isfinite(pending7)?"YES":"NO");
    Serial.printf("pH 7: %.2f mV | pH 4: %.2f mV\n",calibration.voltage7,calibration.voltage4);
    Serial.printf("VERIFY7: %s | VERIFY4: %s | Verification restore: %s\n",
      verificationLabel(v7Ready,verificationExpired7,verificationFailed7,verificationRestorePending),
      verificationLabel(v4Ready,verificationExpired4,verificationFailed4,verificationRestorePending),
      verificationRestorePending?"WAITING_FOR_UTC":"COMPLETE");
    Serial.printf("Config: %s | Wi-Fi: %s | UTC: %s | Firebase AUTH: %s | Authenticated UID: %s\n",
      configOK?"READY":"INVALID",
      wifiReady?"CONNECTED":"OFFLINE",utcReady?"READY":"WAITING",
      authReady?"READY":"PENDING",uidReady?"MATCH":"MISMATCH");
    Serial.printf("Measurement stability: %s | Samples: %d/%d\n",
      stableNow()?"STABLE":"WAITING/UNSTABLE",windowCount,WINDOW_SIZE);
    Serial.printf("Mode: %s | Cloud publishing: %s\n",monitoring.diagnostic()?"SENSOR TEST":monitoring.fish()?"EXPERIMENTAL FISH":"CALIBRATION/TEST",monitoring.diagnostic()?"TEST ONLY":monitoring.live()?"ARMED":"OFF");
    bool diagReady=monitoring.diagnostic()&&testEligible()&&transportReady;
    bool fishReady=monitoring.live()&&eligibleReading()&&transportReady;
    Serial.printf("Cloud transport readiness: %s | Diagnostic write readiness: %s | Fish write readiness: %s\n",
      transportReady?"READY":"BLOCKED",diagReady?"READY":"BLOCKED",fishReady?"READY":"BLOCKED");
    const char* suspension=publishingSuspensionReason();
    if(suspension) Serial.printf("Publishing suspended: %s\n",suspension);
    Serial.printf("Publish retry interval: %lu ms | Consecutive failures: %lu\n",
      (unsigned long)publishRetryMs,(unsigned long)publishFailures);
    if(monitoring.diagnostic()) Serial.printf("Test medium: %s\n",testMedium);
    Serial.printf("Pending CAL7: %.2f | CAL4: %.2f\n",pending7,pending4);
  }
  void showHelp(){
    Serial.println("CAL7, CAL4, VERIFY7, VERIFY4, NEW, STATUS, AUTH, TESTLED, TESTPH, START, FISH, LIVE, SAVE, STOP, RESET, HELP");
    Serial.println("START: actual fish only; BLE notifications and eligible cloud samples every 5s. STOP stays OFF.");
    Serial.println("FISH: verified actual fish, local BLE notifications and LEDs without internet; LIVE adds cloud writes.");
    Serial.println("SAVE: one eligible raw sensor record to /readings; STOP: disable fish and cloud mode.");
    Serial.println("TESTWATER, TESTBUFFER4, TESTBUFFER7: diagnostic cloud snapshots only. STOP before changing liquids.");
    Serial.println("LEDs are active-HIGH (HIGH=ON): green <6.50; yellow 6.50 to <7.20; red >=7.20.");
    Serial.println("Only pH 4-7 is supported by this calibration; extrapolated, invalid, unverified, or unstable readings stay INCONCLUSIVE.");
    Serial.println("TESTLED runs a local physical LED sequence only; TESTPH is a simulated label demo.");
    Serial.println("BLE command characteristic accepts TESTLED, TESTPH, STATUS only; no calibration/cloud commands over BLE.");
    Serial.println("RESET erases calibration; do not use for normal startup.");
  }
  void handleCommand(String cmd){
    cmd.trim(); cmd.toUpperCase();
    if(cmd=="NEW"){stopFish("NEW selected a new measurement window");resetWindow();Serial.println("Measurement window cleared; select a publishing mode again for the new medium.");}
    else if(cmd=="CAL7") captureCalibration(7);
    else if(cmd=="CAL4") captureCalibration(4);
    else if(cmd=="VERIFY7") verifyBuffer(7);
    else if(cmd=="VERIFY4") verifyBuffer(4);
    else if(cmd=="STATUS") showStatus();
    else if(cmd=="AUTH") {clearToken();authAttempted=false;authRetryMs=AUTH_RETRY_MS;Serial.println("Authentication requested; selected publishing mode retained, writes paused until authentication succeeds.");}
    else if(cmd=="TESTLED") testLEDs(false);
    else if(cmd=="TESTPH") testLEDs(true);
    else if(cmd=="TESTWATER") startSensorTest("WATER");
    else if(cmd=="TESTBUFFER4") startSensorTest("BUFFER4");
    else if(cmd=="TESTBUFFER7") startSensorTest("BUFFER7");
    else if(cmd=="FISH"){
      stopFish("explicit FISH mode selection"); resetWindow();
      if(monitoring.startFish(calibrationReady()&&verificationReady(),false)){Serial.println("EXPERIMENTAL FISH mode: actual fish only. Cloud OFF until LIVE.");}
      else Serial.println("FISH blocked: complete VERIFY7 and VERIFY4.");
    }
    else if(cmd=="START"){
      stopFish("explicit START mode selection"); resetWindow();
      verificationReady();
      bool calReady=calibrationReady();
      bool v7Ready=verification7Ready();
      bool v4Ready=verification4Ready();
      bool setupReady=calReady&&v7Ready&&v4Ready&&configOK;
      Serial.printf("START readiness: calibration=%s VERIFY7=%s VERIFY4=%s config=%s Wi-Fi=%s UTC=%s AUTH=%s UID=%s stable=%s mode=LIVE_FISH\n",
        calReady?"READY":"BLOCKED",
        v7Ready?"READY":verificationExpired7?"EXPIRED":"PENDING",
        v4Ready?"READY":verificationExpired4?"EXPIRED":"PENDING",
        configOK?"READY":"BLOCKED",
        WiFi.status()==WL_CONNECTED?"CONNECTED":"OFFLINE",
        clockReady()?"READY":"WAITING",
        tokenReady()?"READY":"PENDING",
        authenticatedUidMatches()?"MATCH":"MISMATCH",
        stableNow()?"STABLE":"WAITING_FOR_FRESH_SAMPLES");
      if(monitoring.startFish(setupReady,true)){
        lastPublish=millis()-LIVE_INTERVAL_MS;
        publishRetryMs=LIVE_INTERVAL_MS; publishFailures=0; lastPublishSuspension="";
        Serial.println("START armed: actual fish only. Automatic telemetry waits for fresh stable samples, Wi-Fi, clock and device authentication.");
      }else Serial.println("START blocked: resolve calibration, verification, or configuration conditions shown above.");
    }
    else if(cmd=="LIVE"){
      if(monitoring.enableLive(calibrationReady()&&verificationReady()&&configOK)){lastPublish=millis()-LIVE_INTERVAL_MS;Serial.println("LIVE armed: eligible actual fish readings only.");}
      else Serial.println("LIVE blocked: enable verified FISH mode first.");
    }
    else if(cmd=="SAVE"){
      if(eligibleReading()&&cloudTransportReady()) saveRequested=true;
      else Serial.println("SAVE blocked: no eligible connected fish reading.");
    }
    else if(cmd=="STOP"){stopFish("operator STOP command");resetWindow();Serial.println("Fish, sensor test and cloud modes OFF. Last database record remains; use timestamp to detect stale data.");}
    else if(cmd=="RESET") resetCalibration();
    else if(cmd=="HELP") showHelp();
    else if(cmd.length()) Serial.println("Unknown command. Type HELP.");
  }
  void serviceBleCommand(){
    char command[sizeof(pendingBleCommand)] = {0};
    bool pending = false;
    portENTER_CRITICAL(&bleCommandMux);
    if (bleCommandPending) {
      strncpy(command, pendingBleCommand, sizeof(command) - 1);
      pendingBleCommand[0] = '\0';
      bleCommandPending = false;
      pending = true;
    }
    portEXIT_CRITICAL(&bleCommandMux);
    if (pending) {
      Serial.printf("BLE diagnostic command received: %s\\n", command);
      handleCommand(String(command));
    }
  }

  void serviceSerial(){
    while(Serial.available()){
      char c=(char)Serial.read();
      if(c=='\r') continue;
      if(c=='\n'){
        if(!commandOverflow) handleCommand(commandBuffer); else Serial.println("Command too long.");
        commandBuffer=""; commandOverflow=false;
      }else if(commandBuffer.length()<48 && !commandOverflow) commandBuffer+=c;
      else commandOverflow=true;
    }
  }
  void printReading(){
    Serial.print("Voltage: "); if(validVoltage) Serial.printf("%.2f mV",filteredVoltage); else Serial.print("N/A");
    Serial.print(" | pH: "); if(isfinite(currentPH)){Serial.printf("%.3f",currentPH);if(currentPH<4.0f||currentPH>7.0f) Serial.print(" (EXTRAPOLATED)");}else Serial.print("N/A");
    Serial.printf(" | ADC: %.1f | Spread: %.2f | Noise: %.2f | Raw: %.2f | Samples: %d/%d",filteredADC,windowSpread,sampleSpread,rawSpread,windowCount,WINDOW_SIZE);
    Serial.printf(" | Reading: %s | Cal: %s | Status: %s | Cloud: %s\n",!validVoltage?"INVALID":windowCount<WINDOW_SIZE?"COLLECTING":stableReading?"STABLE":"UNSTABLE",calibrated?"SAVED":"REQUIRED",freshnessStatus,monitoring.diagnostic()?"TEST ONLY":monitoring.live()?"ARMED":"OFF");
  }
  void setup(){
    Serial.begin(115200);
    pinMode(PH_PIN,INPUT); pinMode(LED_GREEN,OUTPUT); pinMode(LED_YELLOW,OUTPUT); pinMode(LED_RED,OUTPUT); allLEDsOff();
    analogReadResolution(12); analogSetPinAttenuation(PH_PIN,ADC_11db);
    storageReady=preferences.begin("aquasense",false);
    Serial.println("\nAQUASENSE V3.5 - SECURE IOT");
    Serial.println("FIRMWARE_ID: AQUASENSE_ESP32_V3.5_AUTO_RECOVERY");
    loadCalibration(); resetWindow(); showHelp();
    startBle();
    configOK=validConfig();
    if(configOK) startWiFi(); else Serial.println("CONFIG ERROR: check local secrets.h. Local calibration still available.");
  }
  void loop(){
    serviceSerial(); serviceBleCommand(); serviceNetwork();
    updateSensor(); freshnessStatus=classifyFreshness(currentPH); setLEDs(freshnessStatus); printReading();
    notifyBleReading();
    reportPublishingState();
    serviceSerial(); serviceBleCommand(); // process STOP/diagnostics before cloud writes
    if(saveRequested){
      saveRequested=false;
      if(!writeMeasurement(true)) Serial.println("SAVE not confirmed. Do not blindly retry; inspect history first.");
    }
    if(monitoring.diagnostic()&&uint32_t(millis()-lastPublish)>=publishRetryMs){
      lastPublish=millis(); writeSensorTest();
    }
    if(monitoring.live()&&uint32_t(millis()-lastPublish)>=publishRetryMs){
      lastPublish=millis(); writeMeasurement(false);
    }
    delay(200);
  }
