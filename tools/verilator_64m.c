// Runs verilator_bin on a thread with a 64 MB stack. macOS gives the main
// thread 8 MB, which is too little for Verilator on this chip. The Makefile
// builds this on macOS and passes the path of verilator_bin.
#include <pthread.h>
#include <spawn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/wait.h>

#ifndef VERILATOR_BIN_PATH
#define VERILATOR_BIN_PATH "/opt/homebrew/opt/verilator/bin/verilator_bin"
#endif

extern char **environ;
static char **g_argv;

static void *worker(void *arg) {
    (void)arg;
    pid_t pid;
    int rc = posix_spawn(&pid, VERILATOR_BIN_PATH, NULL, NULL, g_argv, environ);
    if (rc != 0) return (void *)(intptr_t)1;
    int status = 0;
    waitpid(pid, &status, 0);
    return (void *)(intptr_t)(WIFEXITED(status) ? WEXITSTATUS(status) : 1);
}

int main(int argc, char **argv) {
    (void)argc;
    g_argv = argv;
    pthread_t th;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, 64 * 1024 * 1024);
    pthread_create(&th, &attr, worker, NULL);
    void *ret = NULL;
    pthread_join(th, &ret);
    return (int)(intptr_t)ret;
}
