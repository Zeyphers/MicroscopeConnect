// Runs with admin rights. macOS hides a USB camera's capture button from apps, so this takes the microscope over
// and passes video and button presses to MicroscopeConnect. It gives the microscope back when the app closes the socket.
// To app: 'V' + length (4 bytes, little endian) + JPEG, or 'B' + 1 + 0,0,0 + (1 pressed, 0 released). From app: one byte, the picture size number.
#include <libusb.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#define TRANSFERS 24
#define PACKETS 64
#define PACKET 1024
#define MAXFRAME (8 << 20)
static libusb_device_handle *h;
static int app = -1, done, closing, live, fid = -1, bad;
static unsigned char frame[MAXFRAME], signal_[32];
static size_t used;

static void tell(char kind, const unsigned char *p, unsigned n) {
    unsigned char head[5] = {kind, n, n >> 8, n >> 16, n >> 24};
    const unsigned char *part[] = {head, p}; size_t len[] = {5, n};
    for (int i = 0; i < 2; i++) for (size_t at = 0; at < len[i];) {
        ssize_t w = write(app, part[i] + at, len[i] - at);
        if (w <= 0) { done = 1; return; }
        at += w;
    }
}
static void on_signal(struct libusb_transfer *t) {
    // UVC status packet: 2 = streaming interface, its number, 0 = button, then 1 pressed or 0 released.
    if (t->status == LIBUSB_TRANSFER_COMPLETED && t->actual_length >= 4 && t->buffer[0] == 2 && t->buffer[2] == 0) tell('B', t->buffer + 3, 1);
    if (t->status == LIBUSB_TRANSFER_NO_DEVICE) done = 1;
    else if (!done) libusb_submit_transfer(t);
}
static void end_frame(void) {
    // Only whole pictures: the JPEG end marker is followed by at most 31 bytes of padding.
    int whole = 0;
    if (!bad && used > 100 && frame[0] == 0xff && frame[1] == 0xd8)
        for (size_t i = used - 2; i > used - 40 && !whole; i--) whole = frame[i] == 0xff && frame[i + 1] == 0xd9;
    if (whole && !done) tell('V', frame, (unsigned)used);
    used = 0; bad = 0;
}
static void on_video(struct libusb_transfer *t) {
    if (t->status == LIBUSB_TRANSFER_COMPLETED) for (int i = 0; i < t->num_iso_packets; i++) {
        struct libusb_iso_packet_descriptor *d = &t->iso_packet_desc[i];
        unsigned char *p = libusb_get_iso_packet_buffer_simple(t, i);
        unsigned n = d->actual_length;
        if (d->status) { bad = 1; continue; }
        if (n < 2 || p[0] < 2 || p[0] > n) continue;
        if ((p[1] & 1) != fid) { end_frame(); fid = p[1] & 1; }
        if (p[1] & 0x40) bad = 1;
        n -= p[0];
        if (used + n > MAXFRAME) { bad = 1; n = 0; }
        memcpy(frame + used, p + p[0], n); used += n;
        if (p[1] & 2) end_frame();
    }
    if (t->status == LIBUSB_TRANSFER_NO_DEVICE) done = 1;
    if (closing || done || libusb_submit_transfer(t)) live--;
}
static void pump(void) { struct timeval tv = {0, 50000}; libusb_handle_events_timeout(0, &tv); }
static int play(struct libusb_transfer **v, int size) {
    closing = 1; for (int i = 0; i < 40 && live > 0; i++) pump();
    closing = 0; live = 0; used = 0; fid = -1;
    libusb_set_interface_alt_setting(h, 1, 0);
    unsigned char p[26] = {1, 0, 1, size, 0x15, 0x16, 5, 0};   // JPEG, this size, 30 fps
    int r;
    if ((r = libusb_control_transfer(h, 0x21, 1, 0x100, 1, p, 26, 1000)) < 0 || (r = libusb_control_transfer(h, 0xa1, 0x81, 0x100, 1, p, 26, 1000)) < 0 ||
        (r = libusb_control_transfer(h, 0x21, 1, 0x200, 1, p, 26, 1000)) < 0 || (r = libusb_set_interface_alt_setting(h, 1, 3)) < 0) return r;
    for (int i = 0; i < TRANSFERS; i++) if (!libusb_submit_transfer(v[i])) live++;
    return live ? 0 : LIBUSB_ERROR_IO;
}
static void quit(int s) { done = 1; }

int main(int argc, char **argv) {
    struct sockaddr_un a = {.sun_family = AF_UNIX};
    if (argc != 2 || strlen(argv[1]) >= sizeof a.sun_path) return 2;
    strcpy(a.sun_path, argv[1]);
    signal(SIGPIPE, SIG_IGN); signal(SIGTERM, quit); signal(SIGINT, quit); signal(SIGHUP, quit);
    app = socket(AF_UNIX, SOCK_STREAM, 0);
    if (connect(app, (struct sockaddr *)&a, sizeof a)) { perror("connect"); return 1; }
    libusb_init(0);
    h = libusb_open_device_with_vid_pid(0, 6975, 8194);
    if (!h) { fputs("The microscope isn't plugged in.\n", stderr); return 1; }
    int r = libusb_detach_kernel_driver(h, 0);
    if (r) { fprintf(stderr, "macOS didn't hand over the microscope (%s).\n", libusb_error_name(r)); libusb_close(h); return 1; }
    if (!(r = libusb_claim_interface(h, 0)) && !(r = libusb_claim_interface(h, 1))) {
        struct libusb_transfer *b = libusb_alloc_transfer(0), *v[TRANSFERS];
        libusb_fill_interrupt_transfer(b, h, 0x83, signal_, sizeof signal_, on_signal, 0, 0);
        r = libusb_submit_transfer(b);
        for (int i = 0; i < TRANSFERS; i++) {
            v[i] = libusb_alloc_transfer(PACKETS);
            libusb_fill_iso_transfer(v[i], h, 0x85, malloc(PACKETS * PACKET), PACKETS * PACKET, PACKETS, on_video, 0, 1000);
            libusb_set_iso_packet_lengths(v[i], PACKET);
        }
        while (!done && !r) {
            struct pollfd f = {app, POLLIN, 0};
            if (poll(&f, 1, 0) > 0) {
                unsigned char size;
                if (read(app, &size, 1) != 1) break;
                if (size >= 1 && size <= 4) r = play(v, size);
            }
            pump();
        }
        done = 1; libusb_cancel_transfer(b);
        for (int i = 0; i < 40 && live > 0; i++) pump();
        pump(); libusb_set_interface_alt_setting(h, 1, 0);
    }
    if (r) fprintf(stderr, "The microscope stopped answering (%s).\n", libusb_error_name(r));
    libusb_release_interface(h, 1); libusb_release_interface(h, 0);
    libusb_attach_kernel_driver(h, 0);
    libusb_close(h);
    return r ? 1 : 0;
}
