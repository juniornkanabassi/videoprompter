#include "include/DeckLinkTimecode.h"
#include "sdk/DeckLinkAPI.h"
#include <CoreFoundation/CoreFoundation.h>
#include <atomic>
#include <chrono>
#include <mutex>
#include <string>
#include <vector>

namespace {

std::string text(CFStringRef s) {
  if (!s) return {};
  char buffer[128] = {};
  CFStringGetCString(s, buffer, sizeof buffer, kCFStringEncodingUTF8);
  CFRelease(s);
  return buffer;
}

struct Reader final : public IDeckLinkInputCallback {
  IDeckLinkInput *input;
  std::string name;
  dltc_callback callback;
  void *context;
  std::mutex lock;
  std::string last;
  bool lastSignal = false;
  std::chrono::steady_clock::time_point lastSent{};
  std::atomic<ULONG> refs{1};
  /// Set before teardown: a late format change must not re-enable an input being released.
  std::atomic<bool> closing{false};
  std::mutex modeLock; // separate from `lock`, which frame callbacks take

  Reader(IDeckLinkInput *i, std::string n, dltc_callback c, void *x) : input(i), name(std::move(n)), callback(c), context(x) {}
  HRESULT QueryInterface(REFIID, LPVOID *) override { return E_NOINTERFACE; }
  ULONG AddRef() override { return ++refs; }
  ULONG Release() override { ULONG r = --refs; if (r == 0) delete this; return r; }

  // The card detects the camera's mode; follow it so frames keep arriving.
  HRESULT VideoInputFormatChanged(BMDVideoInputFormatChangedEvents, IDeckLinkDisplayMode *mode, BMDDetectedVideoInputFormatFlags flags) override {
    if (closing) return S_OK;
    BMDPixelFormat format = (flags & bmdDetectedVideoInputRGB444) ? bmdFormat8BitBGRA : bmdFormat8BitYUV;
    std::lock_guard<std::mutex> guard(modeLock); // teardown takes it too, so the two never overlap
    if (closing) return S_OK;
    input->PauseStreams();
    input->EnableVideoInput(mode->GetDisplayMode(), format, bmdVideoInputEnableFormatDetection);
    input->FlushStreams();
    input->StartStreams();
    return S_OK;
  }

  HRESULT VideoInputFrameArrived(IDeckLinkVideoInputFrame *frame, IDeckLinkAudioInputPacket *) override {
    if (!frame) return S_OK;
    bool signal = (frame->GetFlags() & bmdFrameHasNoInputSource) == 0;
    std::string value;
    IDeckLinkTimecode *timecode = nullptr;
    if (signal && frame->GetTimecode(bmdTimecodeRP188Any, &timecode) == S_OK && timecode) {
      CFStringRef s = nullptr;
      if (timecode->GetString(&s) == S_OK) value = text(s);
      timecode->Release();
    }
    auto now = std::chrono::steady_clock::now();
    std::lock_guard<std::mutex> guard(lock);
    if (value == last && signal == lastSignal && now - lastSent < std::chrono::milliseconds(250)) return S_OK;
    last = value; lastSignal = signal; lastSent = now;
    callback(context, name.c_str(), value.empty() ? nullptr : value.c_str(), signal ? 1 : 0);
    return S_OK;
  }
};

std::mutex readersLock;
std::vector<Reader *> readers;

}  // namespace

extern "C" int dltc_start(const char *wanted, dltc_callback callback, void *context) {
  dltc_stop();
  IDeckLinkIterator *iterator = CreateDeckLinkIteratorInstance();
  if (!iterator) return -1;
  std::lock_guard<std::mutex> guard(readersLock);
  IDeckLink *device = nullptr;
  while (readers.empty() && iterator->Next(&device) == S_OK) { // the first input with that name only
    CFStringRef s = nullptr;
    std::string name = device->GetDisplayName(&s) == S_OK ? text(s) : std::string();
    bool skip = !wanted || name != wanted;
    IDeckLinkInput *input = nullptr;
    if (!skip && device->QueryInterface(IID_IDeckLinkInput, (void **)&input) == S_OK) {
      auto *reader = new Reader(input, name, callback, context);
      // Busy (another app captures it) or unsupported: leave it alone.
      if (input->SetCallback(reader) == S_OK && input->EnableVideoInput(bmdModeHD1080p25, bmdFormat8BitYUV, bmdVideoInputEnableFormatDetection) == S_OK && input->StartStreams() == S_OK) {
        readers.push_back(reader);
      } else {
        input->DisableVideoInput();
        input->SetCallback(nullptr);
        input->Release();
        reader->Release();
      }
    }
    device->Release();
  }
  iterator->Release();
  return (int)readers.size();
}

extern "C" void dltc_stop(void) {
  std::lock_guard<std::mutex> guard(readersLock);
  for (Reader *reader : readers) {
    reader->closing = true;
    { std::lock_guard<std::mutex> wait(reader->modeLock); } // let a format change already running finish
    reader->input->StopStreams();
    reader->input->DisableVideoInput();
    reader->input->SetCallback(nullptr);
    reader->input->Release();
    reader->Release();
  }
  readers.clear();
}
