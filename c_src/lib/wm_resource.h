
#pragma once

#include "wm_entity.h"
#include "wm_entity_utils.h"
#include "wm_resource.h"

#include <vector>

namespace swm {

class SwmResource : public SwmEntity {
 public:
  SwmResource();
  SwmResource(const char *, int &);

  virtual void print(const std::string &prefix, const char separator) const;

  void set_name(const std::string &);
  void set_count(const uint64_t &);
  void set_hooks(const std::vector<std::string> &);
  void set_properties(const std::vector<SwmTupleAtomBuff> &);
  void set_prices(const std::map<std::string, std::string> &);
  void set_usage_time(const uint64_t &);
  void set_resources(const std::vector<SwmResource> &);

  std::string get_name() const;
  uint64_t get_count() const;
  std::vector<std::string> get_hooks() const;
  std::vector<SwmTupleAtomBuff> get_properties() const;
  std::map<std::string, std::string> get_prices() const;
  uint64_t get_usage_time() const;
  std::vector<SwmResource> get_resources() const;

 private:
  std::string name;
  uint64_t count = 0;
  std::vector<std::string> hooks;
  std::vector<SwmTupleAtomBuff> properties;
  std::map<std::string, std::string> prices;
  uint64_t usage_time = 0;
  std::vector<SwmResource> resources;
};

int ei_buffer_to_resource(const char *, int &, std::vector<SwmResource> &);
int ei_buffer_to_resource(const char *, int &, SwmResource &);

}  // namespace swm
