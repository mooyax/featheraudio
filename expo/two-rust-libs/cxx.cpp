#include <stdexcept>
#include <vector>

extern "C" int cxx(int n) {
  std::vector<int> v{1, 2, 3};
  try {
    return v.at(n);
  } catch (const std::out_of_range &) {
    return -1;
  }
}
