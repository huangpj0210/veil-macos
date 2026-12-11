#include "policy.h"

#include <algorithm>
#include <cctype>

#include "include/cef_parser.h"

namespace veil {

namespace {

std::string Lower(std::string value) {
  std::transform(value.begin(), value.end(), value.begin(), [](unsigned char c) { return std::tolower(c); });
  return value;
}

bool EndsWith(const std::string& value, const std::string& suffix) {
  return value.size() >= suffix.size() && value.compare(value.size() - suffix.size(), suffix.size(), suffix) == 0;
}

bool HostMatchesPattern(const std::string& host, const std::string& pattern) {
  if (pattern.rfind("*.", 0) == 0) {
    std::string domain = pattern.substr(2);
    if (domain.empty()) return false;
    return host == domain || EndsWith(host, "." + domain);
  }
  return host == pattern;
}

}  // namespace

void NavigationPolicy::Set(bool allow_all, std::vector<std::string> hosts, std::vector<std::string> denied_hosts) {
  allow_all_ = allow_all;
  hosts_.clear();
  for (auto& host : hosts) {
    std::string lowered = Lower(std::move(host));
    if (!lowered.empty()) hosts_.push_back(std::move(lowered));
  }
  denied_hosts_.clear();
  for (auto& host : denied_hosts) {
    std::string lowered = Lower(std::move(host));
    if (!lowered.empty()) denied_hosts_.push_back(std::move(lowered));
  }
}

bool IsIPv4Loopback(const std::string& host) {
  int octets = 0;
  size_t pos = 0;
  int first = -1;
  while (pos < host.size() && octets < 4) {
    size_t dot = host.find('.', pos);
    std::string part = dot == std::string::npos ? host.substr(pos) : host.substr(pos, dot - pos);
    if (part.empty() || part.size() > 3) return false;
    int value = 0;
    for (char c : part) {
      if (c < '0' || c > '9') return false;
      value = value * 10 + (c - '0');
    }
    if (value > 255) return false;
    if (octets == 0) first = value;
    ++octets;
    if (dot == std::string::npos) {
      pos = host.size();
      break;
    }
    pos = dot + 1;
    if (pos == host.size()) return false;
  }
  return octets == 4 && pos == host.size() && first == 127;
}

bool NavigationPolicy::IsLoopback(const std::string& raw) {
  std::string host = Lower(raw);
  if (!host.empty() && host.front() == '[' && host.back() == ']') {
    host = host.substr(1, host.size() - 2);
  }
  return host == "localhost" || EndsWith(host, ".localhost") || host == "::1" || host == "0.0.0.0" ||
         IsIPv4Loopback(host);
}

bool NavigationPolicy::IsDenied(const std::string& url) const {
  if (denied_hosts_.empty()) return false;
  CefURLParts parts;
  if (!CefParseURL(url, parts)) return false;
  std::string scheme = Lower(CefString(&parts.scheme).ToString());
  if (scheme != "http" && scheme != "https") return false;
  std::string host = Lower(CefString(&parts.host).ToString());
  for (const auto& denied : denied_hosts_) {
    if (HostMatchesPattern(host, denied)) return true;
  }
  return false;
}

bool NavigationPolicy::Allows(const std::string& url) const {
  if (IsDenied(url)) {
    return false;
  }
  if (allow_all_) {
    return true;
  }
  CefURLParts parts;
  if (!CefParseURL(url, parts)) {
    return false;
  }
  std::string scheme = Lower(CefString(&parts.scheme).ToString());
  if (scheme == "about") {
    return Lower(url) == "about:blank";
  }
  if (scheme != "http" && scheme != "https") {
    return false;
  }
  std::string host = Lower(CefString(&parts.host).ToString());
  if (IsLoopback(host)) {
    return true;
  }
  for (const auto& allowed : hosts_) {
    if (HostMatchesPattern(host, allowed)) {
      return true;
    }
  }
  return false;
}

}  // namespace veil
