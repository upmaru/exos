#include <stdio.h>

// Standalone executable for the two literal operands of ExOS.Process.Echo.
int main(int argc, char **argv) {
    if (argc != 3)
        return 1;
    return printf("%s %s\n", argv[1], argv[2]) < 0 || fflush(stdout) != 0;
}
