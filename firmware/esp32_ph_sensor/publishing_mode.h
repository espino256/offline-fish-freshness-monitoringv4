#pragma once

// Operator intent is independent of transport availability. Only an explicit
// command can arm publishing; a network/token reconnect can never undo STOP.
class PhPublishingMode {
 public:
  enum class Mode { idle, localFish, liveFish, diagnostic };

  bool fish() const { return mode_ == Mode::localFish || live(); }
  bool live() const { return mode_ == Mode::liveFish; }
  bool diagnostic() const { return mode_ == Mode::diagnostic; }
  void stop() { mode_ = Mode::idle; }

  void transportLost() {
    // Transport availability gates writes; it does not change operator intent.
  }

  bool startFish(bool verified, bool publish) {
    stop();
    if (!verified) return false;
    mode_ = publish ? Mode::liveFish : Mode::localFish;
    return true;
  }

  bool enableLive(bool verified) {
    if (!verified || !fish()) return false;
    mode_ = Mode::liveFish;
    return true;
  }

  bool startDiagnostic(bool verified) {
    stop();
    if (!verified) return false;
    mode_ = Mode::diagnostic;
    return true;
  }

  bool mayPublishFish(bool qualityReady, bool transportReady) const {
    return live() && qualityReady && transportReady;
  }

 private:
  Mode mode_ = Mode::idle;
};
