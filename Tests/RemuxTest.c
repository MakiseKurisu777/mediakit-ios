#include <stdio.h>
#include <stdlib.h>
#include "Remux.h"

int main(int argc, char **argv)
{
    if (argc != 5)
        return 2;
    char message[256] = {0};
    int status = hls_make_mp4(argv[1], argv[2], atoi(argv[3]), strtod(argv[4], NULL),
                               NULL, NULL, message, sizeof(message));
    if (status < 0)
        fprintf(stderr, "%s\n", message);
    return status < 0;
}
