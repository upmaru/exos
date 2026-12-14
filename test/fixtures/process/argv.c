#include <stdio.h>
#include <unistd.h>

extern char **environ;

int main(int argc, char **argv) {
    char directory[4096];
    if (!getcwd(directory, sizeof(directory)) || !getuid() || !geteuid())
        return 1;
    printf("%s%c", directory, 0);
    for (int i = 1; i < argc; i++)
        printf("%s%c", argv[i], 0);
    for (char **env = environ; *env; ++env)
        printf("%s%c", *env, 0);
    return 0;
}
