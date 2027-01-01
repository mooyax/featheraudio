// Objective-C, C++ and two Rust libraries in one binary, each catching its own failure.
#import <Foundation/Foundation.h>

int one(int n, int *dropped);
int two(int n, int *dropped);
int cxx(int n);

static int objc(NSUInteger n) {
  @try {
    return [@[ @1, @2, @3 ][n] intValue];
  } @catch (NSException *e) {
    return -1;
  }
}

int main(void) {
  int a = 0, b = 0;
  BOOL fine = one(1, &a) == 2 && two(1, &b) == 2 && cxx(1) == 2 && objc(1) == 2;
  BOOL caught = one(9, &a) == -1 && two(9, &b) == -1 && cxx(9) == -1 && objc(9) == -1;
  printf("fine %d, caught %d, cleaned up %d %d\n", fine, caught, a, b);
  return fine && caught && a == 2 && b == 2 ? 0 : 1;
}
