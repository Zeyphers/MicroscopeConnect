"""MicroscopeConnect for Windows and Linux. Never tried with a real microscope.

python microscopeconnect.py              start the app
python microscopeconnect.py --selftest   check it with simulated pictures
"""
import sys
import threading
import time
from datetime import datetime
from pathlib import Path

import cv2
import numpy as np

FOLDER = Path.home() / "Pictures" / "MicroscopeConnect"
SIZES = {"1280 × 720 (smoothest)": (1280, 720), "1920 × 1080": (1920, 1080), "3840 × 2160 (slow)": (3840, 2160)}


def new_file(kind, ext):
    FOLDER.mkdir(parents=True, exist_ok=True)
    now = f"{datetime.now():%Y-%m-%d %H.%M.%S.%f}"[:-3]
    return FOLDER / f"{kind} {now}.{ext}"


def save(kind, image, ext="png"):
    # cv2.imwrite fails without an error when a Windows folder name has accents in it.
    ok, data = cv2.imencode("." + ext, image)
    if not ok:
        raise OSError("the picture couldn't be encoded")
    path = new_file(kind, ext)
    path.write_bytes(data.tobytes())
    return path


def small_gray(image, width=480):
    g = cv2.cvtColor(image, cv2.COLOR_BGR2GRAY)
    return cv2.resize(g, (width, round(g.shape[0] * width / g.shape[1])), interpolation=cv2.INTER_AREA)


class FocusStack:
    """Averages all frames, weighted so heavily towards the sharpest that the rest barely count."""

    def __init__(self):
        self.sums = self.weights = self.image = None
        self.grain, self.count = np.inf, 0
        self.pose = np.eye(2, 3, dtype=np.float32)

    def add(self, frame):
        """Returns False if the frame doesn't match the stack."""
        h, w = frame.shape[:2]
        if self.image is None:
            self.sums, self.weights = np.zeros((h, w, 3), np.float32), np.zeros((h, w), np.float32)
        elif self.image.shape != frame.shape:
            return False
        else:
            try:
                score, pose = cv2.findTransformECC(small_gray(self.image), small_gray(frame), self.pose.copy(), cv2.MOTION_AFFINE,
                                                   (cv2.TERM_CRITERIA_EPS | cv2.TERM_CRITERIA_COUNT, 40, 1e-4), None, 5)
            except cv2.error:
                return False
            if score < 0.7 or np.abs(pose[:, 2]).max() > 96 or np.abs(pose[:, :2] - np.eye(2)).max() > 0.2:
                return False
            self.pose = pose
        # Without the first blur, camera grain counts as detail.
        step, area = max(1, w // 960) * 2 + 1, max(3, w // 140) * 2 + 1
        gray = cv2.blur(cv2.cvtColor(frame, cv2.COLOR_BGR2GRAY).astype(np.float32), (step, step))
        sharp = cv2.blur(np.abs(cv2.Laplacian(gray, cv2.CV_32F)), (area, area))
        # The plainest parts of the blurriest frame show how much grain is left.
        self.grain = min(self.grain, float(np.percentile(sharp[::10, ::10], 5)))
        weight = (np.maximum(0, sharp - self.grain * 1.05) + 0.05) ** 6
        full = self.pose.copy()
        full[:, 2] *= w / 480
        how = cv2.INTER_LINEAR | cv2.WARP_INVERSE_MAP
        weight = cv2.warpAffine(weight, full, (w, h), flags=how)
        self.sums += cv2.warpAffine(frame, full, (w, h), flags=how).astype(np.float32) * weight[..., None]
        self.weights += weight
        self.image = np.clip(self.sums / np.maximum(self.weights, 1e-12)[..., None] + 0.5, 0, 255).astype(np.uint8)
        self.count += 1
        return True


class Scan:
    """Keeps a frame each time the view has moved far enough, then joins them all at the end."""
    LIMIT = 80  # shortcut: all frames are joined at once in memory, join as you go if people need bigger scans

    def __init__(self):
        self.frames, self.last = [], None

    def add(self, frame):
        gray = small_gray(frame).astype(np.float32)
        if self.last is not None:
            if len(self.frames) >= self.LIMIT:
                return False
            (x, y), _ = cv2.phaseCorrelate(self.last, gray, cv2.createHanningWindow(gray.shape[::-1], cv2.CV_32F))
            if max(abs(x) / gray.shape[1], abs(y) / gray.shape[0]) < 0.2:
                return True
        self.frames.append(frame.copy())
        self.last = gray
        return True

    def join(self):
        """Returns the joined picture and how many frames had to be left out."""
        if len(self.frames) < 2:
            raise ValueError("Move the microscope further before finishing")
        stitcher = cv2.Stitcher.create(cv2.Stitcher_SCANS)
        status, image = stitcher.stitch(self.frames)
        if status != cv2.Stitcher_OK:
            raise ValueError("The pictures couldn't be joined. Move more slowly, over something with more detail")
        return image, len(self.frames) - len(stitcher.component())


def open_camera(index, size):
    backend = {"win32": cv2.CAP_DSHOW, "linux": cv2.CAP_V4L2}.get(sys.platform, cv2.CAP_ANY)
    camera = cv2.VideoCapture(index, backend)
    camera.set(cv2.CAP_PROP_FOURCC, cv2.VideoWriter_fourcc(*"MJPG"))
    camera.set(cv2.CAP_PROP_FRAME_WIDTH, size[0])
    camera.set(cv2.CAP_PROP_FRAME_HEIGHT, size[1])
    return camera


def likely_camera():
    """Linux lists camera names. Windows doesn't without extra software, so the user picks there."""
    for name in sorted(Path("/sys/class/video4linux").glob("video*/name")):
        if "GENERAL" in name.read_text(errors="ignore"):
            return int(name.parent.name[5:])
    return 0


class App:
    FPS = 20

    def __init__(self, root, open_camera=open_camera):
        import tkinter as tk
        from tkinter import ttk
        self.root, self.open_camera = root, open_camera
        self.index, self.size = likely_camera(), SIZES["1920 × 1080"]
        self.turns, self.mirror, self.flip = 0, False, False
        self.frame, self.job, self.note, self.frozen = None, None, "", None
        self.writer, self.started, self.written, self.video = None, 0, 0, None
        self.lock, self.running, self.reopen = threading.Lock(), True, False
        root.title("MicroscopeConnect")
        root.geometry("1280x800")
        root.configure(bg="black")
        bar = ttk.Frame(root, padding=8)
        bar.pack(side="bottom", fill="x")
        self.status = ttk.Label(root, padding=6, anchor="center")
        self.status.pack(side="bottom", fill="x")
        self.view = tk.Label(root, bg="black")
        self.view.pack(fill="both", expand=True)
        self.buttons = {}
        for name, action in [("Photo", self.photo), ("Record", self.record), ("Freeze", self.freeze), ("Focus stack", lambda: self.begin(FocusStack())),
                             ("Scan", lambda: self.begin(Scan())), ("Finish", self.finish), ("Discard", self.discard),
                             ("Rotate", self.rotate), ("Mirror", self.toggle_mirror), ("Flip", self.toggle_flip), ("Next camera", self.next_camera)]:
            self.buttons[name] = ttk.Button(bar, text=name, command=action)
            self.buttons[name].pack(side="left", padx=3)
        size = ttk.Combobox(bar, values=list(SIZES), state="readonly", width=24)
        size.set("1920 × 1080")
        size.bind("<<ComboboxSelected>>", lambda _: self.set_size(size.get()))
        size.pack(side="right")
        self.size_box = size
        root.bind("<space>", lambda e: self.photo() if e.widget is root else None)
        root.protocol("WM_DELETE_WINDOW", self.close)
        self.threads = [threading.Thread(target=t, daemon=True) for t in (self.read, self.work)]
        for t in self.threads:
            t.start()
        self.draw()

    # Background threads. They never touch the window.

    def read(self):
        while self.running:
            self.reopen = False
            camera = self.open_camera(self.index, self.size)
            misses = 0
            while self.running and not self.reopen and misses < 20:
                ok, frame = camera.read()
                if not ok:
                    misses += 1
                    time.sleep(0.05)
                    continue
                misses = 0
                if self.turns:
                    frame = np.ascontiguousarray(np.rot90(frame, -self.turns))
                if self.mirror:
                    frame = cv2.flip(frame, 1)
                if self.flip:
                    frame = cv2.flip(frame, 0)
                with self.lock:
                    self.frame = frame
                    if self.writer:
                        # The camera's speed varies, so repeat or skip frames to keep the video in real time.
                        while self.written < (time.monotonic() - self.started) * self.FPS:
                            self.writer.write(frame)
                            self.written += 1
            camera.release()
            self.frame = None
            if self.running and not self.reopen:
                self.note = "No picture. Plug the microscope in and turn it on, or try Next camera"
                time.sleep(1)

    def work(self):
        last = None
        while self.running:
            frame, job = self.frame, self.job
            if job is None or frame is None or frame is last:
                time.sleep(0.01)
                continue
            last = frame
            try:
                ok = job.add(frame)
            except Exception as e:
                self.note = f"Couldn't use that frame: {e}"
                continue
            if isinstance(job, FocusStack):
                self.note = f"Focus stack: {job.count} pictures. " + ("Turn the focus wheel slowly, then press Finish" if ok else "This doesn't match. Move back a little")
            else:
                self.note = f"Scan: {len(job.frames)} pictures. " + ("Move slowly, then press Finish" if ok else "That's the most it can join. Press Finish")

    # Buttons

    def photo(self):
        image = self.frozen if self.frozen is not None else self.frame
        if image is not None:
            self.store("Photo", image)

    def store(self, kind, image, extra=""):
        try:
            self.note = f"Saved {save(kind, image)}{extra}"
            return True
        except (OSError, cv2.error) as e:
            self.note = f"Couldn't save: {e}"
            return False

    def record(self):
        with self.lock:
            if self.writer:
                self.writer.release()
                self.writer, self.note = None, f"Saved {self.video}"
                return
            if self.frame is None:
                return
            try:
                self.video = new_file("Video", "mp4")
            except OSError as e:
                self.note = f"Couldn't record: {e}"
                return
            h, w = self.frame.shape[:2]
            writer = cv2.VideoWriter(str(self.video), cv2.VideoWriter_fourcc(*"mp4v"), self.FPS, (w, h))
            if not writer.isOpened():
                self.note = "Couldn't start the video"
                return
            self.writer, self.started, self.written, self.note = writer, time.monotonic(), 0, "Recording"

    def freeze(self):
        self.frozen = self.frame if self.frozen is None else None

    def begin(self, job):
        self.frozen, self.job = None, job

    def finish(self):
        job, self.job = self.job, None
        if isinstance(job, FocusStack):
            # A failed save keeps the stack so it can be tried again.
            if job.image is not None and not self.store("Focus stack", job.image):
                self.job = job
        elif job:
            self.note = "Joining the pictures. This can take a minute"
            self.joining = threading.Thread(target=self.join, args=(job,))
            self.joining.start()

    def join(self, job):
        try:
            image, missing = job.join()
        except (ValueError, cv2.error) as e:
            self.note = str(e)
            return
        self.store("Scan", image, f" ({missing} pictures didn't fit and were left out)" if missing else "")

    def discard(self):
        self.job, self.note = None, "Discarded"

    def rotate(self):
        self.turns = (self.turns + 1) % 4

    def toggle_mirror(self):
        self.mirror = not self.mirror

    def toggle_flip(self):
        self.flip = not self.flip

    def next_camera(self):
        self.index, self.reopen = (self.index + 1) % 6, True
        self.note = f"Trying camera {self.index}"

    def set_size(self, name):
        self.size, self.reopen = SIZES[name], True
        self.root.focus_set()

    def close(self):
        if isinstance(self.job, FocusStack) and self.job.count > 1 or isinstance(self.job, Scan) and len(self.job.frames) > 1:
            self.finish()
        if self.writer:
            self.record()
        self.running = False
        self.threads[0].join(2)
        self.root.destroy()

    def draw(self):
        from PIL import Image, ImageTk
        job = self.job
        image = self.frozen if self.frozen is not None else job.image if isinstance(job, FocusStack) and job.image is not None else self.frame
        if image is not None:
            w, h = max(self.view.winfo_width(), 2), max(self.view.winfo_height(), 2)
            k = min(w / image.shape[1], h / image.shape[0])
            shown = cv2.resize(image, (max(1, int(image.shape[1] * k)), max(1, int(image.shape[0] * k))), interpolation=cv2.INTER_AREA)
            self.shown = ImageTk.PhotoImage(Image.fromarray(cv2.cvtColor(shown, cv2.COLOR_BGR2RGB)))
            self.view.configure(image=self.shown)
        busy = bool(self.writer or job)
        for name in ("Rotate", "Mirror", "Flip", "Next camera"):
            self.buttons[name].state(["disabled" if busy else "!disabled"])
        self.size_box.state(["disabled" if busy else "!disabled"])
        for name in ("Focus stack", "Scan"):
            self.buttons[name].state(["disabled" if job else "!disabled"])
        for name in ("Finish", "Discard"):
            self.buttons[name].state(["!disabled" if job else "disabled"])
        self.buttons["Record"].configure(text="Stop" if self.writer else "Record")
        self.buttons["Freeze"].configure(text="Freeze" if self.frozen is None else "Unfreeze")
        self.status.configure(text=self.note)
        self.root.after(33, self.draw)


def texture(w, h, seed=1):
    rng = np.random.default_rng(seed)
    image = np.zeros((h, w, 3), np.float32)
    for size, strength in ((4, 60), (16, 70), (64, 70)):
        image += cv2.resize(rng.random((h // size + 1, w // size + 1, 3), np.float32), (w, h), interpolation=cv2.INTER_CUBIC) * strength
    return np.clip(image + 20, 0, 255).astype(np.uint8)


def selftest(window):
    global FOLDER
    import tempfile
    rng = np.random.default_rng(2)

    # A tilted surface: sharp on the left at first, on the right at the end.
    truth, stack = texture(960, 540), FocusStack()
    blurs = [truth.astype(np.float32)] + [cv2.GaussianBlur(truth, (0, 0), s).astype(np.float32) for s in range(1, 9)]
    best = np.inf
    for i in range(16):
        level = np.abs(np.linspace(0, 1, 960) - i / 15) * 8
        frame = np.zeros_like(blurs[0])
        for n, b in enumerate(blurs):
            frame += b * np.maximum(0, 1 - np.abs(level - n))[None, :, None].astype(np.float32)
        zoom = np.float32([[1 + i * 0.001, 0, i * 0.3], [0, 1 + i * 0.001, 0]])
        frame = cv2.warpAffine(frame + rng.normal(0, 2, frame.shape).astype(np.float32), zoom, (960, 540), borderMode=cv2.BORDER_REFLECT)
        frame = np.clip(frame, 0, 255).astype(np.uint8)
        assert stack.add(frame), f"frame {i} didn't match"
        if i == 0:
            best = np.abs(frame.astype(float) - truth)[30:-30, 30:-30].mean()
    error = np.abs(stack.image.astype(float) - truth)[30:-30, 30:-30].mean()
    print(f"focus stack: error {error:.1f}, one frame {best:.1f}")
    assert error < best * 0.7
    assert not stack.add(texture(960, 540, 9)), "accepted a different place"

    surface, scan = texture(1800, 1000, 3), Scan()
    for x in range(0, 1000, 40):
        scan.add(surface[100:640, x:x + 800])
    image, missing = scan.join()
    print(f"scan: {len(scan.frames)} pictures joined into {image.shape[1]} × {image.shape[0]}, {missing} left out")
    assert missing == 0 and image.shape[1] > 1500

    with tempfile.TemporaryDirectory() as folder:
        FOLDER = Path(folder) / "Bilder é"
        assert cv2.imdecode(np.frombuffer(save("Photo", truth).read_bytes(), np.uint8), 1).shape == truth.shape
        if window:
            window_test(truth)
    print("all passed")


def window_test(picture):
    """Runs the real window with a pretend camera and presses its buttons."""
    import tkinter as tk

    class Camera:
        def read(self):
            time.sleep(0.03)
            return True, picture.copy()

        def release(self):
            pass

    root, errors = tk.Tk(), []
    root.report_callback_exception = lambda *e: errors.append(e[1])
    app = App(root, lambda index, size: Camera())

    def run(seconds):
        root.after(int(seconds * 1000), root.quit)
        root.mainloop()

    run(1)
    for press, wait in (("Photo", 0.5), ("Record", 1.5), ("Record", 0.3), ("Focus stack", 2), ("Finish", 0.5), ("Rotate", 0.5)):
        app.buttons[press].invoke()
        run(wait)
    assert not errors, errors
    assert app.shown.height() > app.shown.width(), "the window doesn't show the rotated picture"
    app.close()
    kinds = {f.name.split(" 2")[0]: f for f in FOLDER.iterdir()}
    print("window saved:", sorted(kinds))
    assert set(kinds) == {"Photo", "Video", "Focus stack"}
    video = cv2.VideoCapture(str(kinds["Video"]))
    assert 20 <= video.get(cv2.CAP_PROP_FRAME_COUNT) <= 45, "the video isn't in real time"
    video.release()


if __name__ == "__main__":
    if "--selftest" in sys.argv:
        selftest("--no-window" not in sys.argv)
    else:
        import tkinter as tk
        root = tk.Tk()
        App(root)
        root.mainloop()
