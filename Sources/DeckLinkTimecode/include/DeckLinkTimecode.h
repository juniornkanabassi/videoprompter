#pragma once
// Reads the timecode a camera sends over HDMI into a Blackmagic DeckLink, for the prompter's REC tally.
// Plain C so Swift can call it. Desktop Video is loaded at run time: without it, dltc_start returns -1.

#ifdef __cplusplus
extern "C" {
#endif

/// Called from a DeckLink thread when an input's timecode changes, and every 250 ms while it stays
/// the same. `timecode` is NULL when the frame carries none; `signal` is 0 when the input has no picture.
typedef void (*dltc_callback)(void *context, const char *input, const char *timecode, int signal);

/// Opens the one DeckLink input called `input` (as Desktop Video names it, e.g. "Cam A"). A DeckLink input
/// serves one client at a time, so this fails while another app captures it. Returns 1 when reading,
/// 0 when that input is missing or busy, -1 without the Desktop Video driver.
int dltc_start(const char *input, dltc_callback callback, void *context);

/// Closes every input dltc_start opened. Returns once no callback is running.
void dltc_stop(void);

#ifdef __cplusplus
}
#endif
