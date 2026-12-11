#include "json.h"

#include <cmath>
#include <limits>

#include "include/cef_parser.h"

namespace veil {

CefRefPtr<CefDictionaryValue> ParseObject(const std::string& json) {
  CefRefPtr<CefValue> value = CefParseJSON(json, JSON_PARSER_RFC);
  if (!value || value->GetType() != VTYPE_DICTIONARY) {
    return nullptr;
  }
  return value->GetDictionary();
}

std::string WriteObject(CefRefPtr<CefDictionaryValue> object) {
  CefRefPtr<CefValue> value = CefValue::Create();
  value->SetDictionary(object);
  return CefWriteJSON(value, JSON_WRITER_DEFAULT).ToString();
}

int GetInt(CefRefPtr<CefDictionaryValue> object, const char* key, int fallback) {
  if (!object || !object->HasKey(key)) {
    return fallback;
  }
  switch (object->GetType(key)) {
    case VTYPE_INT:
      return object->GetInt(key);
    case VTYPE_DOUBLE: {
      double d = object->GetDouble(key);
      if (!std::isfinite(d) || d < static_cast<double>(std::numeric_limits<int>::min()) ||
          d > static_cast<double>(std::numeric_limits<int>::max())) {
        return fallback;
      }
      return static_cast<int>(d);
    }
    default:
      return fallback;
  }
}

double GetDouble(CefRefPtr<CefDictionaryValue> object, const char* key, double fallback) {
  if (!object || !object->HasKey(key)) {
    return fallback;
  }
  switch (object->GetType(key)) {
    case VTYPE_INT:
      return object->GetInt(key);
    case VTYPE_DOUBLE: {
      double d = object->GetDouble(key);
      return std::isfinite(d) ? d : fallback;
    }
    default:
      return fallback;
  }
}

bool GetBool(CefRefPtr<CefDictionaryValue> object, const char* key, bool fallback) {
  if (!object || !object->HasKey(key) || object->GetType(key) != VTYPE_BOOL) {
    return fallback;
  }
  return object->GetBool(key);
}

std::string GetString(CefRefPtr<CefDictionaryValue> object, const char* key) {
  if (!object || !object->HasKey(key) || object->GetType(key) != VTYPE_STRING) {
    return std::string();
  }
  return object->GetString(key).ToString();
}

std::vector<std::string> GetStrings(CefRefPtr<CefDictionaryValue> object, const char* key) {
  std::vector<std::string> result;
  if (!object || !object->HasKey(key) || object->GetType(key) != VTYPE_LIST) {
    return result;
  }
  CefRefPtr<CefListValue> list = object->GetList(key);
  for (size_t i = 0; i < list->GetSize(); ++i) {
    if (list->GetType(i) == VTYPE_STRING) {
      result.push_back(list->GetString(i).ToString());
    }
  }
  return result;
}

CefRefPtr<CefListValue> MakeList(const std::vector<std::string>& values) {
  CefRefPtr<CefListValue> list = CefListValue::Create();
  for (size_t i = 0; i < values.size(); ++i) {
    list->SetString(i, values[i]);
  }
  return list;
}

}  // namespace veil
