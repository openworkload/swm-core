
#pragma once

#include "wm_entity.h"
#include "wm_entity_utils.h"

#include <vector>

namespace swm {

class SwmProcess : public SwmEntity {
 public:
  SwmProcess();
  SwmProcess(const char *, int &);

  virtual void print(const std::string &prefix, const char separator) const;

  void set_pid(const int64_t &);
  void set_state(const std::string &);
  void set_exitcode(const int64_t &);
  void set_signal(const int64_t &);
  void set_comment(const std::string &);

  int64_t get_pid() const;
  std::string get_state() const;
  int64_t get_exitcode() const;
  int64_t get_signal() const;
  std::string get_comment() const;

 private:
  int64_t pid = 0;
  std::string state;
  int64_t exitcode = 0;
  int64_t signal = 0;
  std::string comment;
};

int ei_buffer_to_process(const char *, int &, std::vector<SwmProcess> &);
int ei_buffer_to_process(const char *, int &, SwmProcess &);

}  // namespace swm
