# JDK Monitor

A small macOS menu bar app that shows the Java Virtual Machines running on your Mac (and in your Docker containers) and lets you inspect them without touching a terminal: live heap, CPU and memory charts, thread dumps, heap dumps, Java Flight Recorder recordings, GC logs and problem notifications.

It is a thin SwiftUI front end for the tools that ship with every JDK (`jcmd` and `jstat`).

## Features

**Monitoring**
- Lists all running JVMs of the current user, with main class, PID, Java version, vendor and uptime.
- Live charts per JVM: heap usage and CPU / resident memory (RSS, or container memory for Docker).
- JVMs inside running Docker containers are shown too, marked with a box icon and the container name.

**Actions per JVM**
- **Thread dump** – with a deadlock banner, thread state counts, a per-thread filter and "Save to Folder".
- **Heap dump** – written to the dump folder, with "Open With" for the result.
- **JFR 60 s** – starts a 60 second Java Flight Recorder recording.
- **Class histogram** (runs a GC), **flags & command line**.
- **Heap dump on OutOfMemoryError** – switches the manageable JVM flag on or off at runtime.
- **GC log** – starts unified GC logging (`VM.log`) in the running JVM (JDK 9+) and stops only the output it added.

**Notifications** (can be switched off in Settings)
- Heap above 90 % of the maximum for about 30 seconds.
- Three or more full GCs within about 30 seconds.
- A Java-level deadlock (checked every 30 seconds).

Affected rows also show a warning label.

## Requirements

- macOS 26 or later (see the deployment target in the Xcode project).
- A JDK that provides `jcmd` and `jstat`. The app uses the default JDK reported by `/usr/libexec/java_home`. A JRE is not enough.
- Optional: the Docker CLI (Docker Desktop, OrbStack, Colima, Rancher Desktop or Homebrew) for container JVMs.

## Build

1. Open `jdkmonitor.xcodeproj` in Xcode.
2. Select your own development team under *Signing & Capabilities*.
3. Build and run the `jdkmonitor` scheme. The app appears in the menu bar.

The app is not sandboxed (it has to start `jcmd`, `jstat` and `docker`) and uses the hardened runtime.

## Settings

| Setting | Meaning |
|---|---|
| Dump folder | Target for heap dumps, JFR recordings, GC logs and saved thread dumps. Defaults to Downloads. The path **must not contain spaces**, because `jcmd` splits its arguments at spaces. |
| Notify on problems | Turns the notifications above on or off. |
| Check for deadlocks every 30 s | Takes a thread dump of each JVM, which pauses it briefly. |
| Include JVMs in Docker containers | Only shown if a Docker CLI was found. |
| Launch at login | Registers the app as a login item. |

## How it works

- **Discovery:** `jcmd -l` lists local JVMs. For Docker, `docker ps` finds the running containers and `docker exec <id> jcmd -l` the JVMs inside them.
- **Heap data:** `jstat -gc <pid>`. **Details** (version, vendor, uptime, max heap, OOM flag): `jcmd VM.system_properties`, `VM.uptime` and `VM.flags -all`, fetched once per JVM.
- **CPU and RSS** of local JVMs are read natively through libproc; for containers they come from `docker stats`.

### Refresh intervals

| What | Interval |
|---|---|
| Local JVM list (a closed JVM disappears) | every 2 s, so about 2–3 s |
| Heap samples and process stats | every 2 s |
| Docker container discovery | about every 10 s, so JVMs in containers can appear or disappear with that delay |
| `docker stats` | about every 4 s |
| Deadlock check | about every 30 s |

Scanning for JVMs and sampling their data run in two separate loops, so a JVM that answers slowly cannot keep a closed JVM in the list. Commands that do not answer in time (for example a JVM suspended in a debugger) are cancelled after 5–20 s; heap dumps and class histograms have no timeout. Such a JVM stays listed but without charts or details.

## Limitations

- Only JVMs of the current user are visible, and `jcmd` must be able to attach to them.
- Container JVMs need a **full JDK** in the image (`jcmd` on the `PATH`) and a running container. JRE-only and distroless images are skipped.
- For container JVMs, heap dumps, JFR files and GC logs are written inside the container first and copied to the dump folder (JFR after the recording ends, about 65 s).
- The JDK used for local JVMs is the system default. A newer `jcmd` can attach to older JVMs, so installing the newest JDK as default gives the best results.

## Installer

`Scripts/postinstall` is the package post-install script. It starts `/Applications/JDKMonitor.app` for the logged-in user after a GUI installation. `resources/` holds the app icon and the DMG background artwork.

## License

Apache License 2.0, see [LICENSE](LICENSE).

## Author

Gerrit Grunwald (see `contributors.txt`).
