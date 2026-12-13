#include <fcntl.h>
#include <linux/fb.h>
#include <stdio.h>
#include <sys/ioctl.h>
#include <unistd.h>

int main(void)
{
    struct fb_var_screeninfo var;
    int fd = open("/dev/fb0", O_RDWR);
    if (fd < 0) {
        perror("open framebuffer");
        return 1;
    }

    if (ioctl(fd, FBIOGET_VSCREENINFO, &var) < 0 ||
        ioctl(fd, FBIOPAN_DISPLAY, &var) < 0) {
        perror("framebuffer ioctl");
        close(fd);
        return 1;
    }

    close(fd);
    return 0;
}
