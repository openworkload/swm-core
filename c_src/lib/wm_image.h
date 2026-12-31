
#pragma once

#include "wm_entity.h"
#include "wm_entity_utils.h"

#include <vector>

namespace swm {

class SwmImage : public SwmEntity {
 public:
  SwmImage();
  SwmImage(const char *, int &);

  virtual void print(const std::string &prefix, const char separator) const;

  void set_name(const std::string &);
  void set_id(const std::string &);
  void set_tags(const std::vector<std::string> &);
  void set_size(const uint64_t &);
  void set_kind(const std::string &);
  void set_status(const std::string &);
  void set_remote_id(const std::string &);
  void set_created(const std::string &);
  void set_updated(const std::string &);
  void set_comment(const std::string &);
  void set_revision(const uint64_t &);

  std::string get_name() const;
  std::string get_id() const;
  std::vector<std::string> get_tags() const;
  uint64_t get_size() const;
  std::string get_kind() const;
  std::string get_status() const;
  std::string get_remote_id() const;
  std::string get_created() const;
  std::string get_updated() const;
  std::string get_comment() const;
  uint64_t get_revision() const;

 private:
  std::string name;
  std::string id;
  std::vector<std::string> tags;
  uint64_t size = 0;
  std::string kind;
  std::string status;
  std::string remote_id;
  std::string created;
  std::string updated;
  std::string comment;
  uint64_t revision = 0;
};

int ei_buffer_to_image(const char *, int &, std::vector<SwmImage> &);
int ei_buffer_to_image(const char *, int &, SwmImage &);

}  // namespace swm
