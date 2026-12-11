// Which main-frame navigations a page may make (BRW-07). The decision about
// what is allowed lives in veild; the kernel only applies the list it is given,
// because a navigation cannot wait for a round trip to the host.
#ifndef VEIL_BROWSER_POLICY_H_
#define VEIL_BROWSER_POLICY_H_

#include <string>
#include <vector>

namespace veil {

class NavigationPolicy {
 public:
  void Set(bool allow_all, std::vector<std::string> hosts, std::vector<std::string> denied_hosts = {});
  bool Allows(const std::string& url) const;
  bool IsDenied(const std::string& url) const;
  bool allow_all() const { return allow_all_; }

  static bool IsLoopback(const std::string& host);

 private:
  // Until veild says otherwise the page belongs to a person: no restriction.
  bool allow_all_ = true;
  // Exact hosts, or "*.example.com" for the domain and its subdomains.
  std::vector<std::string> hosts_;
  std::vector<std::string> denied_hosts_;
};

}  // namespace veil

#endif  // VEIL_BROWSER_POLICY_H_
