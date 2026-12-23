/* hdspset code value [code value ...]: sets parameters of the audio driver,
   by the numbers in <sys/hdsp.h>; hdspset code prints one. */
typedef int I;
I open(char *, I), ioctl(I, I, void *), printf(char *, ...), atoi(char *); void exit(I), perror(char *);
void main_(I count, char **words) {
    I buffer[64], fd = open("/dev/hdsp/hdsp0master", 2), index;
    if (fd < 0) { perror("hdsp0master"); exit(1); }
    buffer[0] = count > 2 ? count : 3;
    for (index = 1; index < count; index++) buffer[index] = atoi(words[index]);
    if (ioctl(fd, count > 2 ? 4 : 5, buffer) < 0) { perror("ioctl"); exit(1); }
    if (count == 2) printf("%d = %d\n", buffer[1], buffer[2]);
    exit(0);
}
