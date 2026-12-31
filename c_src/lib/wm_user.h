
#pragma once

#include "wm_entity.h"
#include "wm_entity_utils.h"

#include <vector>

namespace swm {

class SwmUser : public SwmEntity {
 public:
  SwmUser();
  SwmUser(const char *, int &);

  virtual void print(const std::string &prefix, const char separator) const;

  void set_id(const std::string &);
  void set_name(const std::string &);
  void set_acl(const std::string &);
  void set_priority(const int64_t &);
  void set_comment(const std::string &);
  void set_revision(const uint64_t &);

  std::string get_id() const;
  std::string get_name() const;
  std::string get_acl() const;
  int64_t get_priority() const;
  std::string get_comment() const;
  uint64_t get_revision() const;

 private:
  std::string id;
  std::string name;
  std::string acl;
  int64_t priority = 0;
  std::string comment;
  uint64_t revision = 0;
};

int ei_buffer_to_user(const char *, int &, std::vector<SwmUser> &);
int ei_buffer_to_user(const char *, int &, SwmUser &);

}  // namespace swm
