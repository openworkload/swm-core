#include "wm_metric.h"

#include <ei.h>

#include <iostream>

using namespace swm;

SwmMetric::SwmMetric() {}

SwmMetric::SwmMetric(const char *buf, int &index) {
  if (!buf) {
    std::cerr << "Could not convert ei buffer into SwmMetric: null" << std::endl;
    mark_decode_failed();
    return;
  }

  int term_size = 0;
  if (ei_decode_tuple_header(buf, &index, &term_size)) {
    std::cerr << "Could not decode SwmMetric header from ei buffer: ";
    ei_print_term(stdout, buf, &index);
    std::cerr << std::endl;
    mark_decode_failed();
    return;
  }

  if (ei_skip_term(buf, &index) < 0) {  // first atom is the term name
    std::cerr << "Could not skip SwmMetric term first atom: ";
    ei_print_term(stderr, buf, &index);
    std::cerr << std::endl;
    mark_decode_failed();
    return;
  }

  if (ei_buffer_to_atom(buf, index, this->name)) {
    std::cerr << "Could not init metric::name at pos 2: ";
    ei_print_term(stderr, buf, &index);
    std::cerr << std::endl;
    mark_decode_failed();
    return;
  }

  if (ei_buffer_to_uint64_t(buf, index, this->value_integer)) {
    std::cerr << "Could not init metric::value_integer at pos 3: ";
    ei_print_term(stderr, buf, &index);
    std::cerr << std::endl;
    mark_decode_failed();
    return;
  }

  if (ei_buffer_to_double(buf, index, this->value_float64)) {
    std::cerr << "Could not init metric::value_float64 at pos 4: ";
    ei_print_term(stderr, buf, &index);
    std::cerr << std::endl;
    mark_decode_failed();
    return;
  }
}

void SwmMetric::set_name(const std::string &new_val) {
  name = new_val;
}

void SwmMetric::set_value_integer(const uint64_t &new_val) {
  value_integer = new_val;
}

void SwmMetric::set_value_float64(const double &new_val) {
  value_float64 = new_val;
}

std::string SwmMetric::get_name() const {
  return name;
}

uint64_t SwmMetric::get_value_integer() const {
  return value_integer;
}

double SwmMetric::get_value_float64() const {
  return value_float64;
}

int swm::ei_buffer_to_metric(const char *buf, int &index, std::vector<SwmMetric> &array) {
  int term_size = 0;
  int term_type = 0;
  const int parsed = ei_get_type(buf, &index, &term_type, &term_size);
  if (parsed < 0) {
    std::cerr << "Could not get term type at position " << index << std::endl;
    return -1;
  }

  if (term_type != ERL_LIST_EXT && term_type != ERL_NIL_EXT) {
    std::cerr << "Could not parse term: not a metric list at " << index << ": " << term_type << std::endl;
    return -1;
  }
  int list_size = 0;
  if (ei_decode_list_header(buf, &index, &list_size) < 0) {
    std::cerr << "Could not parse list for metric at position " << index << std::endl;
    return -1;
  }
  if (list_size == 0) {
    return 0;
  }
  if (!nested_ei_count_ok(list_size)) {
    std::cerr << "EI list size " << list_size << " exceeds max " << kMaxNestedEiElements << std::endl;
    return -1;
  }

  array.reserve(list_size);
  for (int i = 0; i < list_size; ++i) {
    int entry_size = 0;
    int sub_term_type = 0;
    const int parsed = ei_get_type(buf, &index, &sub_term_type, &entry_size);
    if (parsed < 0) {
      std::cerr << "Could not get term type at position " << index << std::endl;
      return -1;
    }
    switch (sub_term_type) {
      case ERL_SMALL_TUPLE_EXT:
      case ERL_LARGE_TUPLE_EXT:
        array.emplace_back(buf, index);
        if (!array.back().decode_ok()) {
          std::cerr << "Could not decode list element at position " << i << std::endl;
          return -1;
        }
        break;
      default:
        std::cerr << "List element (at position " << i << ") is not a tuple" << std::endl;
        return -1;
    }
  }
  if (ei_skip_term(buf, &index) < 0) {  // last element of a list is empty list
    std::cerr << "Could not skip list tail" << std::endl;
    return -1;
  }

  return 0;
}

int swm::ei_buffer_to_metric(const char *buf, int &index, SwmMetric &obj) {
  obj = SwmMetric(buf, index);
  return obj.decode_ok() ? 0 : -1;
}

void SwmMetric::print(const std::string &prefix, const char separator) const {
  std::cerr << prefix << name << separator;
  std::cerr << prefix << value_integer << separator;
  std::cerr << prefix << value_float64 << separator;
  std::cerr << std::endl;
}
