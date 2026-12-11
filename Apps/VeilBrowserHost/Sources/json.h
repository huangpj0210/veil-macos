// Small helpers over CEF's JSON values for control messages and events.
#ifndef VEIL_BROWSER_JSON_H_
#define VEIL_BROWSER_JSON_H_

#include <string>
#include <vector>

#include "include/cef_values.h"

namespace veil {

CefRefPtr<CefDictionaryValue> ParseObject(const std::string& json);
std::string WriteObject(CefRefPtr<CefDictionaryValue> object);

// Numbers arrive as int or double depending on how they were written.
int GetInt(CefRefPtr<CefDictionaryValue> object, const char* key, int fallback = 0);
double GetDouble(CefRefPtr<CefDictionaryValue> object, const char* key, double fallback = 0);
bool GetBool(CefRefPtr<CefDictionaryValue> object, const char* key, bool fallback = false);
std::string GetString(CefRefPtr<CefDictionaryValue> object, const char* key);
std::vector<std::string> GetStrings(CefRefPtr<CefDictionaryValue> object, const char* key);

CefRefPtr<CefListValue> MakeList(const std::vector<std::string>& values);

}  // namespace veil

#endif  // VEIL_BROWSER_JSON_H_
