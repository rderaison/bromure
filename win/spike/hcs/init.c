#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/mount.h>
#include <sys/socket.h>
#include <sys/reboot.h>
#include <linux/vm_sockets.h>
static void say(const char *s) { int fd = open("/dev/console", O_WRONLY); if (fd >= 0) { write(fd, s, strlen(s)); close(fd); } }
int main(void) {
  mkdir("/dev", 0755); mkdir("/proc", 0755); mkdir("/sys", 0755);
  mount("devtmpfs", "/dev", "devtmpfs", 0, 0); mount("proc", "/proc", "proc", 0, 0); mount("sysfs", "/sys", "sysfs", 0, 0);
  say("BROMURE-SPIKE: init up\n");
  /* guest -> host: connect CID 2 port 5800 */
  for (int i = 0; i < 50; i++) {
    int s = socket(AF_VSOCK, SOCK_STREAM, 0);
    struct sockaddr_vm a = {0}; a.svm_family = AF_VSOCK; a.svm_cid = VMADDR_CID_HOST; a.svm_port = 5800;
    if (connect(s, (struct sockaddr*)&a, sizeof a) == 0) {
      const char *m = "hello from guest\n"; write(s, m, strlen(m)); close(s); say("BROMURE-SPIKE: sent to host\n"); break; }
    close(s); usleep(200000);
  }
  /* host -> guest: listen port 5801, echo one line then power off on "off" */
  int l = socket(AF_VSOCK, SOCK_STREAM, 0);
  struct sockaddr_vm b = {0}; b.svm_family = AF_VSOCK; b.svm_cid = VMADDR_CID_ANY; b.svm_port = 5801;
  if (bind(l, (struct sockaddr*)&b, sizeof b) || listen(l, 4)) say("BROMURE-SPIKE: listen failed\n");
  else say("BROMURE-SPIKE: listening 5801\n");
  for (;;) {
    int c = accept(l, 0, 0); if (c < 0) continue;
    char buf[256]; ssize_t n = read(c, buf, sizeof buf - 1);
    if (n > 0) { buf[n] = 0; write(c, "echo:", 5); write(c, buf, n); say("BROMURE-SPIKE: echoed\n");
      if (!strncmp(buf, "off", 3)) { close(c); sync(); reboot(RB_POWER_OFF); } }
    close(c);
  }
}
