import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

late String firmware;
late String publishingMode;
late String freshnessLed;

String functionBody(String signature) {
  return _functionBody(firmware, signature);
}

String publishingModeBody(String signature) {
  return _functionBody(publishingMode, signature);
}

String freshnessLedBody(String signature) {
  return _functionBody(freshnessLed, signature);
}

String _functionBody(String source, String signature) {
  final start = source.indexOf(signature);
  expect(start, isNot(-1), reason: 'Missing firmware function: $signature');
  final open = source.indexOf('{', start);
  expect(open, isNot(-1));
  var depth = 0;
  for (var i = open; i < source.length; i++) {
    if (source[i] == '{') depth++;
    if (source[i] == '}') {
      depth--;
      if (depth == 0) return source.substring(open, i + 1);
    }
  }
  fail('Unclosed function body: $signature');
}

void main() {
  setUpAll(() {
    firmware = File(
      'firmware/esp32_ph_sensor/esp32_ph_sensor.ino',
    ).readAsStringSync();
    publishingMode = File(
      'firmware/esp32_ph_sensor/publishing_mode.h',
    ).readAsStringSync();
    freshnessLed = File(
      'firmware/esp32_ph_sensor/freshness_led.h',
    ).readAsStringSync();
  });

  test('boot defers NVS verification validation until UTC is ready', () {
    final load = functionBody('void loadVerifications()');
    final network = functionBody('void serviceNetwork()');
    expect(load, contains('if(!clockReady())'));
    expect(load, contains('verificationRestorePending=true'));
    expect(load, contains('return;'));
    expect(
      network,
      contains('if(verificationRestorePending) loadVerifications();'),
    );
    expect(
      network.indexOf('if(!clockReady()) return;'),
      lessThan(network.indexOf('loadVerifications();')),
    );
  });

  test('authentication and token refresh do not mutate verification state', () {
    final authCommand = firmware.substring(
      firmware.indexOf('else if(cmd=="AUTH")'),
      firmware.indexOf('else if(cmd=="TESTLED")'),
    );
    expect(authCommand, isNot(contains('verified7=')));
    expect(authCommand, isNot(contains('verified4=')));
    final signIn = functionBody('bool signIn()');
    final network = functionBody('void serviceNetwork()');
    expect(signIn, isNot(contains('invalidateVerifications')));
    expect(network, isNot(contains('invalidateVerifications')));
    expect(network, isNot(contains('verified7=false')));
    expect(network, isNot(contains('verified4=false')));
  });

  test(
    'Wi-Fi loss, NEW, STOP and measurement resets preserve verification',
    () {
      final reset = functionBody('void resetWindow()');
      final stop = functionBody('void stopFish(const char* reason=');
      expect(reset, isNot(contains('verified7')));
      expect(reset, isNot(contains('verified4')));
      expect(stop, isNot(contains('verified7')));
      expect(stop, isNot(contains('verified4')));
      final commands = functionBody('void handleCommand(String cmd)');
      for (final command in ['NEW', 'STOP']) {
        final start = commands.indexOf('cmd=="$command"');
        expect(start, isNot(-1));
        final next = commands.indexOf('else if(cmd==', start + 1);
        final branch = commands.substring(
          start,
          next < 0 ? commands.length : next,
        );
        expect(branch, contains('resetWindow()'));
        expect(branch, isNot(contains('invalidateVerifications')));
      }
    },
  );

  test('verification timestamps remain independent per buffer', () {
    final save = functionBody('void saveVerifications()');
    final verify = functionBody('void verifyBuffer(int target)');
    expect(save, contains('verified7?verifiedAt7:0'));
    expect(save, contains('verified4?verifiedAt4:0'));
    expect(save, isNot(contains('time(nullptr)')));
    expect(verify, contains('verifiedAt7=pass?verifiedAt:0'));
    expect(verify, contains('verifiedAt4=pass?verifiedAt:0'));
    expect(verify, contains('if(!clockReady())'));
    expect(verify, contains('invalidateVerification(target)'));
    expect(verify, isNot(contains('invalidateVerifications()')));
  });

  test(
    'expired, corrupt, and calibration-mismatched NVS records are rejected',
    () {
      final valid = functionBody('bool verificationUsable(time_t when)');
      final load = functionBody('void loadVerifications()');
      expect(valid, contains('when>=MIN_CLOCK'));
      expect(valid, contains('nowUtc>=when'));
      expect(valid, contains('nowUtc-when<=VERIFY_VALIDITY_SEC'));
      expect(
        load,
        contains('getBytesLength("phverify21")!=sizeof(VerificationData)'),
      );
      expect(load, contains('getBytes("phverify21",&v,sizeof(v))!=sizeof(v)'));
      expect(load, contains('v.version!=calibration.version'));
      expect(load, contains('v.voltage7!=calibration.voltage7'));
      expect(load, contains('v.voltage4!=calibration.voltage4'));
    },
  );

  test(
    'recalibration preserves old state until a new calibration is saved',
    () {
      final calibration = functionBody('void captureCalibration(int point)');
      final cal7 = calibration.substring(
        calibration.indexOf('if(point==7)'),
        calibration.indexOf('if(!isfinite(pending7))'),
      );
      expect(cal7, isNot(contains('invalidateVerifications')));
      expect(cal7, isNot(contains('verified7=false')));
      expect(cal7, isNot(contains('verified4=false')));
      final commit = calibration.substring(
        calibration.indexOf('calibration=check'),
      );
      expect(commit, contains('invalidateVerifications()'));
    },
  );

  test('a failed physical check invalidates only the corresponding buffer', () {
    final invalidate = functionBody('void invalidateVerification(int target)');
    expect(invalidate, contains('if(target==7)'));
    expect(invalidate, contains('verified7=false'));
    expect(invalidate, contains('else if(target==4)'));
    expect(invalidate, contains('verified4=false'));
    expect(invalidate, isNot(contains('invalidateVerifications()')));
  });

  test('STATUS, diagnostic mode, and fish mode share readiness predicates', () {
    final status = functionBody('void showStatus()');
    final diagnostic = functionBody('void startSensorTest(const char* medium)');
    final diagnosticGate = functionBody('bool testEligible()');
    final fishGate = functionBody('bool eligibleReading()');
    final commands = functionBody('void handleCommand(String cmd)');
    expect(status, contains('calibrationReady()'));
    expect(status, contains('verificationReady()'));
    expect(diagnostic, contains('calibrationReady()'));
    expect(diagnostic, contains('verificationReady()'));
    expect(diagnosticGate, contains('calibrationReady()'));
    expect(diagnosticGate, contains('verificationReady()'));
    expect(fishGate, contains('calibrationReady()'));
    expect(fishGate, contains('verificationReady()'));
    expect(
      commands,
      contains('monitoring.startFish(calibrationReady()&&verificationReady()'),
    );
  });

  test(
    'diagnostic and fish writes use the matched UID and verified transport',
    () {
      final request = functionBody('int httpsRequest(');
      final cloud = functionBody('bool cloudTransportReady()');
      final diagnostic = functionBody('void writeSensorTest()');
      final fish = functionBody('bool writeMeasurement(bool historical)');
      expect(request, isNot(contains('Authorization')));
      expect(
        functionBody('String firebaseRequestUrl(const String &path)'),
        contains('"?auth="'),
      );
      expect(cloud, contains('firebaseAuthReady()'));
      expect(
        functionBody('bool firebaseAuthReady()'),
        contains('authenticatedUidMatches()'),
      );
      expect(diagnostic, contains('"/sensor_tests/"'));
      expect(diagnostic, contains('authenticatedUid'));
      expect(diagnostic, contains('cloudTransportReady()'));
      expect(fish, contains('"/telemetry/"'));
      expect(fish, contains('authenticatedUid'));
      expect(fish, contains('cloudTransportReady()'));
    },
  );

  test('publishing gates require fresh stable and range-valid readings', () {
    final stable = functionBody('bool stableNow()');
    final diagnostic = functionBody('bool testEligible()');
    final fish = functionBody('bool eligibleReading()');
    expect(stable, contains('stableReading'));
    expect(stable, contains('MAX_SAMPLE_GAP_MS'));
    expect(diagnostic, contains('stableNow()'));
    expect(diagnostic, contains('currentPH>=0'));
    expect(diagnostic, contains('currentPH<=14'));
    expect(diagnostic, contains('filteredADC>0'));
    expect(diagnostic, contains('filteredVoltage>=MIN_VOLTAGE'));
    expect(fish, contains('stableReading'));
    expect(fish, contains('currentPH>=4.0f'));
    expect(fish, contains('currentPH<=7.0f'));
  });

  test('NVS writes are checked and firmware ID is advanced', () {
    final save = functionBody('void saveVerifications()');
    expect(save, contains('preferences.putBytes("phverify21"'));
    expect(save, contains('preferences.getBytes("phverify21"'));
    expect(save, contains('stored.verifiedAt7!=v.verifiedAt7'));
    expect(firmware, contains('AQUASENSE_ESP32_V3.5_AUTO_RECOVERY'));
  });

  test('diagnostic intent survives Wi-Fi and HTTPS transport failures', () {
    final transportLost = publishingModeBody('void transportLost()');
    final network = functionBody('void serviceNetwork()');
    final diagnosticWrite = functionBody('void writeSensorTest()');
    expect(transportLost, isNot(contains('stop()')));
    expect(network, contains('monitoring.transportLost()'));
    expect(network, isNot(contains('clearToken()')));
    expect(diagnosticWrite, isNot(contains('stopFish(')));
    expect(
      functionBody('void handleDatabaseAuthFailure(int code)'),
      isNot(contains('stopFish(')),
    );
    expect(publishingMode, contains('enum class Mode'));
  });

  test('TESTBUFFER4 arms the diagnostic mode for its selected medium', () {
    final commands = functionBody('void handleCommand(String cmd)');
    final start = commands.indexOf('cmd=="TESTBUFFER4"');
    expect(start, isNot(-1));
    expect(
      commands.substring(start, start + 80),
      contains('startSensorTest("BUFFER4")'),
    );
    final diagnostic = functionBody('void startSensorTest(const char* medium)');
    expect(diagnostic, contains('monitoring.startDiagnostic(true)'));
    expect(diagnostic, contains('testMedium=medium'));
    expect(diagnostic, contains('verification7Ready()'));
    expect(diagnostic, contains('verification4Ready()'));
    expect(
      diagnostic,
      contains('if(!calReady||!v7Ready||!v4Ready||!configOK)'),
    );
    final blockStart = diagnostic.indexOf(
      'if(!calReady||!v7Ready||!v4Ready||!configOK)',
    );
    final blockEnd = diagnostic.indexOf('return;', blockStart);
    final blockingGate = diagnostic.substring(blockStart, blockEnd);
    expect(blockingGate, isNot(contains('wifiReady')));
    expect(blockingGate, isNot(contains('authReady')));
    expect(
      diagnostic,
      contains(
        'writes are suspended until network, UTC, Firebase authentication, and UID checks are ready',
      ),
    );
  });

  test('Firebase ID tokens use the RTDB REST auth query parameter', () {
    final url = functionBody('String firebaseRequestUrl(const String &path)');
    final request = functionBody('int httpsRequest(');
    final diagnostic = functionBody('void writeSensorTest()');
    expect(url, contains('"?auth="'));
    expect(url, contains('"&print=silent"'));
    expect(request, isNot(contains('Authorization')));
    expect(request, contains('host,path'));
    expect(diagnostic, contains('"/sensor_tests/"'));
    expect(diagnostic, contains('authenticatedUid'));
    expect(diagnostic, contains('record["timestamp"][".sv"]="timestamp"'));
  });

  test(
    '401 retries authentication but 403 preserves token and operator intent',
    () {
      final failureHandler = functionBody(
        'void handleDatabaseAuthFailure(int code)',
      );
      final unauthorized = failureHandler.substring(
        failureHandler.indexOf('if(code==401)'),
        failureHandler.indexOf('}else if(code==403)'),
      );
      final forbidden = failureHandler.substring(
        failureHandler.indexOf('else if(code==403)'),
      );
      expect(unauthorized, contains('clearToken()'));
      expect(unauthorized, contains('authRetryMs=AUTH_RETRY_MS'));
      expect(forbidden, isNot(contains('clearToken()')));
      expect(forbidden, contains('publishing intent retained'));
    },
  );

  test(
    'valid ID tokens are retained through proactive refresh and Wi-Fi loss',
    () {
      final ready = functionBody('bool tokenReady()');
      final refreshDue = functionBody('bool tokenRefreshDue()');
      final signIn = functionBody('bool signIn()');
      final network = functionBody('void serviceNetwork()');
      expect(ready, contains('tokenLifetime'));
      expect(signIn, contains('tokenLifetime=seconds*1000UL'));
      expect(signIn, contains('tokenRefreshAfter='));
      expect(refreshDue, contains('tokenRefreshAfter'));
      expect(network, contains('(!tokenReady()||tokenRefreshDue())'));
      expect(network, isNot(contains('clearToken()')));
    },
  );

  test('DNS, HTTPS, authentication, and publishing retries are bounded', () {
    final request = functionBody('int httpsRequest(');
    final network = functionBody('void serviceNetwork()');
    final retry = functionBody(
      'void recordPublishResult(bool success,const char* destination)',
    );
    expect(firmware, contains('AUTH_RETRY_MAX_MS=300000'));
    expect(firmware, contains('PUBLISH_RETRY_MAX_MS=60000'));
    expect(request, contains('WiFi.hostByName(host,resolved)'));
    expect(request, contains('client.setHandshakeTimeout(15)'));
    expect(request, contains('HTTPClient::errorToString(code)'));
    expect(network, contains('min(authRetryMs*2,AUTH_RETRY_MAX_MS)'));
    expect(retry, contains('min(publishRetryMs*2,PUBLISH_RETRY_MAX_MS)'));
  });

  test('armed publishing resumes only when readiness gates pass', () {
    final report = functionBody('void reportPublishingState()');
    final loop = functionBody('void loop()');
    final diagnostic = functionBody('void writeSensorTest()');
    expect(report, contains('PUBLISH SUSPENDED'));
    expect(report, contains('PUBLISH RESUMED'));
    expect(loop, contains('monitoring.diagnostic()'));
    expect(loop, contains('monitoring.live()'));
    expect(loop, contains('publishRetryMs'));
    expect(diagnostic, contains('!testEligible() || !cloudTransportReady()'));
  });

  test('STOP cancels intent and reconnect does not re-arm publishing', () {
    final stop = functionBody('void stopFish(');
    final commands = functionBody('void handleCommand(String cmd)');
    final network = functionBody('void serviceNetwork()');
    expect(stop, contains('monitoring.stop()'));
    expect(stop, contains('PUBLISH MODE OFF: reason=%s'));
    expect(commands, contains('stopFish("operator STOP command")'));
    expect(network, isNot(contains('monitoring.startDiagnostic')));
    expect(network, isNot(contains('monitoring.startFish')));
    expect(
      publishingModeBody('void transportLost()'),
      isNot(contains('stop()')),
    );
  });

  test(
    'fish LED classification remains independent from publishing transport',
    () {
      final write = functionBody('bool writeMeasurement(bool historical)');
      final network = functionBody('void serviceNetwork()');
      final loop = functionBody('void loop()');
      expect(write, isNot(contains('allLEDsOff()')));
      expect(network, isNot(contains('allLEDsOff()')));
      expect(loop, contains('setLEDs(freshnessStatus)'));
    },
  );

  test('experimental pH LED thresholds include exact boundary values', () {
    final classifier = freshnessLedBody(
      'inline const char* experimentalFreshnessLED(',
    );
    expect(classifier, contains('!isfinite(ph)'));
    expect(classifier, contains('ph < LED_MIN_PH || ph > LED_MAX_PH'));
    expect(freshnessLed, contains('constexpr float LED_MIN_PH = 4.00f'));
    expect(freshnessLed, contains('constexpr float LED_MAX_PH = 7.00f'));
    expect(classifier, contains('ph < FRESH_LIMIT'));
    expect(classifier, contains('ph < SPOILED_LIMIT'));
    expect(classifier, contains('return "SPOILED"'));
    expect(
      freshnessLed,
      contains('Not a validated food-safety determination.'),
    );
  });

  test('LED eligibility rejects unverified and extrapolated fish readings', () {
    final classify = functionBody('const char* classifyFreshness(float ph)');
    expect(classify, contains('!monitoring.fish()'));
    expect(classify, contains('!calibrationReady()'));
    expect(classify, contains('!verificationReady()'));
    expect(classify, contains('!validVoltage'));
    expect(classify, contains('!stableReading'));
    expect(classify, contains('ph<4.0f || ph>7.0f'));
    expect(classify, isNot(contains('cloudTransportReady')));
    expect(classify, isNot(contains('WiFi.status')));
  });

  test('each freshness state drives only its assigned active-high LED', () {
    final leds = functionBody('void setLEDs(const char* status)');
    expect(leds, contains('strcmp(status,"FRESH")==0?HIGH:LOW'));
    expect(leds, contains('strcmp(status,"MODERATE")==0?HIGH:LOW'));
    expect(leds, contains('strcmp(status,"SPOILED")==0'));
    expect(leds, isNot(contains('SPOILED_WARNING_UNVERIFIED')));
    expect(leds, contains('digitalWrite(LED_GREEN'));
    expect(leds, contains('digitalWrite(LED_YELLOW'));
    expect(leds, contains('digitalWrite(LED_RED'));
    expect(
      functionBody('void allLEDsOff()'),
      contains('digitalWrite(LED_RED,LOW)'),
    );
  });

  test('TESTLED is local-only and exercises all physical outputs', () {
    final testLeds = functionBody('void testLEDs(bool simulated)');
    final commands = functionBody('void handleCommand(String cmd)');
    expect(commands, contains('cmd=="TESTLED") testLEDs(false)'));
    expect(testLeds, contains('"PHYSICAL LED TEST"'));
    expect(testLeds, contains('setLEDs(states[i])'));
    expect(testLeds, contains('allLEDsOff()'));
    expect(testLeds, isNot(contains('writeMeasurement')));
    expect(testLeds, isNot(contains('writeSensorTest')));
  });

  test('BLE sends only verified stable fish readings, never diagnostics', () {
    final eligible = functionBody('bool bleEligibleReading()');
    final notify = functionBody('void notifyBleReading()');
    expect(eligible, contains('monitoring.fish()'));
    expect(eligible, contains('calibrationReady()'));
    expect(eligible, contains('verificationReady()'));
    expect(eligible, contains('stableReading'));
    expect(eligible, contains('currentPH>=4.0f && currentPH<=7.0f'));
    expect(notify, contains('if(!bleEligibleReading())'));
    expect(notify, contains('record["status"]="valid"'));
    expect(notify, contains('record["measurementId"]'));
    expect(notify, contains('record["timestamp"]'));
    expect(notify, contains('blePhCharacteristic->notify()'));
  });

  test('BLE UUID contract and buffer commands remain separate', () {
    expect(firmware, contains('AQUASENSE_ESP32'));
    expect(firmware, contains('8d53dc1d-1db7-4cd3-868b-8a527460aa84'));
    expect(firmware, contains('5a87b4ef-3bfa-4a1c-9a3d-3d6b2f3a7201'));
    final commands = functionBody('void handleCommand(String cmd)');
    expect(commands, contains('cmd=="VERIFY4"'));
    expect(commands, contains('verifyBuffer(4)'));
    expect(commands, contains('cmd=="VERIFY7"'));
    expect(commands, contains('verifyBuffer(7)'));
    expect(commands, contains('cmd=="TESTBUFFER4"'));
    expect(commands, contains('startSensorTest("BUFFER4")'));
    expect(commands, contains('cmd=="TESTBUFFER7"'));
    expect(commands, contains('startSensorTest("BUFFER7")'));
    final diagnostic = functionBody('void startSensorTest(const char* medium)');
    expect(diagnostic, contains('monitoring.startDiagnostic(true)'));
    expect(diagnostic, contains('testMedium=medium'));
    expect(diagnostic, isNot(contains('monitoring.startFish')));
  });
}
