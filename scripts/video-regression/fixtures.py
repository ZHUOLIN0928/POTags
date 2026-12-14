"""Generate synthetic clips and independently check streams, presentation times and samples."""
import array
import hashlib
import json
import subprocess
import sys

# Display width, height, duration (ms), intended shot boundaries (ms).
CASES = {
    "chroma.mp4": (320, 180, 6000, [2000, 4000]),
    "cuts.mp4": (320, 180, 5700, [2000, 4000]),
    "portrait.mov": (180, 320, 3000, []),
    "vfr.mp4": (320, 180, 66000, [22000, 44000]),
}
BROKEN = "broken.mp4"
TONES = [(1000, 2000), (5500, 5700)]


def require(condition, message):
    if not condition:
        raise ValueError(message)


def hashes(media):
    result = {}
    for name in sorted([*CASES, BROKEN]):
        path = media / name
        require(not path.is_symlink() and path.is_file(), f"missing or replaced fixture: {name}")
        result[name] = hashlib.sha256(path.read_bytes()).hexdigest()
    return result


def ffmpeg(*args):
    return subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-xerror", *args],
                          stdout=subprocess.PIPE, check=True, timeout=60).stdout


def generate(root):
    media = root / "media"
    media.mkdir()
    # Distinct luminance geometry, not just a change in hue (pHash works in grayscale).
    scenes = [
        "color=red,drawgrid=w=40:h=180:t=8:c=white",
        "color=lime,drawgrid=w=320:h=30:t=6:c=black",
        "color=blue,drawbox=x=95:y=25:w=130:h=130:c=white:t=fill",
    ]
    codec = ["-c:v", "libx264", "-threads", "1", "-pix_fmt", "yuv420p", "-g", "20", "-bf", "0"]
    for name, rate, durations in [("cuts.mp4", 10, [2, 2, 1.7]), ("vfr.mp4", 8, [22] * 3)]:
        inputs = []
        for scene, dur in zip(scenes, durations):
            source, pattern = scene.split(",", 1)
            inputs += ["-f", "lavfi", "-i", f"{source}:s=320x180:r={rate}:d={dur},{pattern}"]
        filters = "[0:v][1:v][2:v]concat=n=3:v=1:a=0"
        audio = []
        if name == "cuts.mp4":
            inputs += ["-f", "lavfi", "-i",
                       "aevalsrc='0.2*sin(2*PI*440*t)*(between(t,1,2)+gte(t,5.5))':s=16000:d=5.7"]
            audio = ["-map", "3:a", "-c:a", "aac"]
        else:
            filters += ",select='lt(t,33)+not(mod(n,2))+eq(n,527)'"
        ffmpeg(*inputs, "-filter_complex", filters + "[out]", "-map", "[out]", *audio,
               "-fps_mode", "vfr", "-enc_time_base:v", f"1:{rate}", *codec, media / name)
    # Identical spatial detail and Rec.709 luma, with strong chromatic cuts.
    # Encode Y=85, varying U,V only for the background (R/G/B).
    colors = []
    for u, v in [(100, 219), (92, 86), (214, 115)]:
        colors += ["-f", "lavfi", "-i", "color=gray:s=320x180:r=10:d=2,"
                   f"lutyuv=y=85:u={u}:v={v},drawgrid=w=64:h=60:t=4:c=white"]
    ffmpeg(*colors, "-filter_complex", "[0:v][1:v][2:v]concat=n=3:v=1:a=0,setparams=colorspace=bt709[out]",
           "-map", "[out]", "-r", "10", "-colorspace", "bt709", *codec, media / "chroma.mp4")
    tmp = root / "landscape.mp4"
    ffmpeg("-f", "lavfi", "-i", "testsrc2=size=320x180:rate=10:duration=3", *codec, tmp)
    ffmpeg("-display_rotation", "90", "-i", tmp, "-c", "copy", media / "portrait.mov")
    tmp.unlink()
    (media / BROKEN).write_bytes((media / "cuts.mp4").read_bytes()[:512])
    return media


def verify(media):
    # A broken file must fail for lack of a movie atom, not for a bad command.
    for name in [*CASES, BROKEN]:
        path = media / name
        result = subprocess.run(["ffprobe", "-v", "error", "-of", "json", "-show_streams",
                                 "-show_format", path], capture_output=True, timeout=20)
        if name == BROKEN:
            require(result.returncode and b"moov atom not found" in result.stderr, "broken fixture")
            print(f"Oracle OK: {name}, expected missing moov atom", file=sys.stderr)
            continue
        result.check_returncode()
        info = json.loads(result.stdout)
        video = next(s for s in info["streams"] if s["codec_type"] == "video")
        rotation = sum(side.get("rotation", 0) for side in video.get("side_data_list", []))
        dims = video["width"], video["height"]
        require(dims == (320, 180), f"{name}: encoded dimensions")
        if rotation % 180 == 90:
            dims = dims[::-1]
        width, height, duration, cuts = CASES[name]
        require(dims == (width, height), f"{name}: display matrix")
        require(abs(float(info["format"]["duration"]) * 1000 - duration) <= 130, f"{name}: duration")
        audio = any(s["codec_type"] == "audio" for s in info["streams"])
        require(audio == (name == "cuts.mp4"), f"{name}: audio presence")
        if audio:
            pcm = array.array("h", ffmpeg("-i", path, "-vn", "-ac", "1", "-ar", "16000",
                                           "-f", "s16le", "-"))
            if sys.byteorder != "little":
                pcm.byteswap()
            for ms in range(0, duration, 100):
                if any(abs(ms - edge) <= 100 for pair in TONES for edge in pair):
                    continue
                samples = pcm[ms * 16:(ms + 100) * 16]
                active = max(map(abs, samples)) > 700
                require(active == any(a <= ms < b for a, b in TONES), f"{name}: tone @{ms}")
            require(max(map(abs, pcm[5600 * 16:5700 * 16])) > 700, "missing tail tone")
        # Decode every frame, including VFR, and compare the spatial mean with its PTS.
        colors = ffmpeg("-i", path, "-an", "-vf", "scale=1:1:flags=area", "-fps_mode", "passthrough",
                        "-pix_fmt", "rgb24", "-f", "rawvideo", "-")
        frames = json.loads(subprocess.check_output([
            "ffprobe", "-v", "error", "-select_streams", "v", "-show_frames",
            "-show_entries", "frame=best_effort_timestamp_time", "-of", "json", path], timeout=30))
        times = [round(float(f["best_effort_timestamp_time"]) * 1000) for f in frames["frames"]]
        require(times and len(colors) == len(times) * 3, f"{name}: decoded frames")
        if name == "chroma.mp4":
            luma = ffmpeg("-i", path, "-vf", "extractplanes=y,scale=1:1:flags=area",
                          "-pix_fmt", "gray", "-f", "rawvideo", "-")
            require(max(luma) - min(luma) <= 2, "chroma: luma drift")
        if name == "vfr.mp4":
            require({b - a for a, b in zip(times, times[1:])} == {125, 250}, "not VFR")
        if cuts:
            require(set(cuts) <= set(times), f"{name}: missing cut PTS")
            for i, t in enumerate(times):
                rgb = colors[i * 3:i * 3 + 3]
                require(rgb.index(max(rgb)) == sum(t >= c for c in cuts), f"{name}: color @{t}")
        print(f"Oracle OK: {name}, {len(times)} frames, {path.stat().st_size} bytes", file=sys.stderr)
