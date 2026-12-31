
#pragma once

#include <cstdint>
#include <string>

namespace swm {

class SwmEntity {
 public:
  virtual ~SwmEntity() = default;
  virtual void print(const std::string &prefix, const char separator) const = 0;

  bool decode_ok() const { return decode_ok_; }

 protected:
  void mark_decode_failed() { decode_ok_ = false; }

 private:
  bool decode_ok_ = true;
};

}  // namespace swm
