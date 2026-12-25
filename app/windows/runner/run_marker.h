#pragma once

namespace run_marker {
void Start();
void Reason(const char* value);
void End(const char* fallback);
void SaveReport(void* window, const char* text, unsigned long size, bool* saved);
}
