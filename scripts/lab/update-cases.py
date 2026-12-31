"""The cases of rehearse-update.sh. The window is driven as a person would, through its menu, its questions and the keyboard.

usage: update-cases.py <work folder> [<case> ...]

It erases the data of Nexo and replaces /Applications/Nexo.app, so it only runs on a disposable CI runner.
"""
import hashlib
import json
import os
import pathlib
import plistlib
import re
import shutil
import signal
import stat
import subprocess
import sys
import threading
import time
import traceback

APP = pathlib.Path("/Applications/Nexo.app")
HOME = pathlib.Path.home()
BASE = HOME / "Library/Application Support/Nexo"
CACHE = HOME / "Library/Caches/local.nexo.desktop"
DOWNLOADS = CACHE / "org.sparkle-project.Sparkle/PersistentDownloads"
PROJECT = HOME / "rehearsal-project"
ROOT = pathlib.Path(__file__).resolve().parents[2]
OFFLINE = "Não foi possível buscar atualizações. Confira a internet."
AUTHORITY = "Authority=Nexo Rehearsal Disposable"
SEARCH = "Buscar atualizações…"


class Failure(Exception):
    pass


def require(condition, why):
    if not condition:
        raise Failure(why)


def say(text):
    print(time.strftime("%H:%M:%S ") + text, flush=True)


def run(*command, check=True, timeout=120):
    result = subprocess.run([str(part) for part in command], capture_output=True, text=True, timeout=timeout)
    if check and result.returncode != 0:
        raise Failure("%s ended with %d: %s" % (
            pathlib.Path(str(command[0])).name, result.returncode, (result.stderr or result.stdout).strip()[-600:]))
    return result.stdout


def until(seconds, what, done, pause=0.1):
    end = time.monotonic() + seconds
    while True:
        value = done()
        if value:
            return value
        require(time.monotonic() < end, "waited %d s for: %s" % (seconds, what))
        time.sleep(pause)


# Processes


def parse_processes(listing):
    found = []
    for line in listing.splitlines():
        pid, _, program = line.strip().partition(" ")
        if pid.isdigit():
            found.append((int(pid), program.strip()))
    return found


def processes(suffix):
    return [pid for pid, program in parse_processes(run("/bin/ps", "-axww", "-o", "pid=,comm=")) if program.endswith(suffix)]


def windows():
    return processes("/Nexo.app/Contents/MacOS/Nexo")


def services():
    return processes("/nexo-service")


def installers():
    listing = parse_processes(run("/bin/ps", "-axww", "-o", "pid=,comm="))
    return [(pid, os.path.basename(program)) for pid, program in listing
            if os.path.basename(program) in ("NexoUpdater", "Autoupdate", "Updater")
            and ("NexoUpdater.app" in program or "local.nexo.desktop" in program)]


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


# The app on the disk


def digest(app):
    """Of every name, link, program bit and byte. Two apps with the same one are the same app."""
    total = hashlib.sha256()
    for folder, folders, files in os.walk(app):
        folders.sort()
        for name in sorted(files + [name for name in folders if os.path.islink(os.path.join(folder, name))]):
            path = os.path.join(folder, name)
            info = os.lstat(path)
            total.update(os.path.relpath(path, app).encode() + b"\0")
            if stat.S_ISLNK(info.st_mode):
                total.update(b"link " + os.readlink(path).encode() + b"\0")
            else:
                with open(path, "rb") as file:
                    total.update(b"%o " % (info.st_mode & 0o111) + hashlib.sha256(file.read()).digest())
    return total.hexdigest()


def version(app=APP):
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    return info["CFBundleShortVersionString"], info["CFBundleVersion"]


class Image:
    """A disk image, mounted while in use."""

    def __init__(self, file, place):
        self.file, self.place = file, place

    def __enter__(self):
        self.place.mkdir(exist_ok=True)
        run("/usr/bin/hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", self.place, self.file)
        return self.place / "Nexo.app"

    def __exit__(self, *_):
        run("/usr/bin/hdiutil", "detach", "-force", self.place, check=False)


def mounted():
    """The files of the disk images in use. The runner has some of its own."""
    return {line.partition(":")[2].strip() for line in run("/usr/bin/hdiutil", "info").splitlines()
            if line.startswith("image-path")}


class Watch(threading.Thread):
    """What the disk and the processes show while something happens, looked at many times a second."""

    def __init__(self):
        super().__init__(daemon=True)
        self.ended = threading.Event()
        self.disk, self.programs = [], set()

    def look(self):
        try:
            seen = version()[0]
            if not os.access(APP / "Contents/MacOS/Nexo", os.X_OK):
                seen += " without its program"
        except (OSError, plistlib.InvalidFileException, KeyError, ValueError) as error:
            seen = "no readable app (%s)" % type(error).__name__
        if not self.disk or self.disk[-1] != seen:
            self.disk.append(seen)

    def run(self):
        turn = 0
        while not self.ended.is_set():
            self.look()
            if turn % 20 == 0:
                try:
                    self.programs.update(name for _, name in installers())
                except (Failure, subprocess.SubprocessError):
                    pass
            turn += 1
            time.sleep(0.005)

    def __enter__(self):
        self.start()
        return self

    def __exit__(self, *_):
        self.ended.set()
        self.join()


# What the person sees and does


class Lab:
    def __init__(self, work):
        self.work = pathlib.Path(work)
        self.site = self.work / "site"
        self.old, self.new = self.built("old"), self.built("new")
        self.driver = self.work / "window-driver"

    def built(self, name):
        app = self.work / name / "Nexo.app"
        return {"version": version(app)[0], "build": version(app)[1], "digest": digest(app)}

    def drive(self, *arguments, timeout=240):
        return run(self.driver, *arguments, timeout=timeout)

    def serve(self, feed, limit=0):
        state = {"feed": feed, "limit": limit, "images": ["new.dmg", "tampered.dmg", "old.dmg"]}
        waiting = self.site / "state.json.new"
        waiting.write_text(json.dumps(state))
        waiting.replace(self.site / "state.json")

    def requests(self):
        log = self.site / "requests.log"
        return log.read_text().splitlines() if log.exists() else []

    def screen(self, pid):
        return self.drive("dump", pid)

    def see(self, pid, text, seconds=30):
        return self.drive("text", pid, seconds, text).strip()

    def recall(self, pid, text, seconds=30):
        """Finds it in the history of the terminal, as a person would: Accessibility gives only the lines in view. The terminal
        may still be coming back, so it goes up and down the whole history until the time is over."""
        end = time.monotonic() + seconds
        while True:
            for lines in (3, -3):
                for turn in range(60):
                    line = next((line for line in self.drive("terminal", pid).splitlines() if text in line), None)
                    if line is not None:
                        say("    read in the terminal, %d lines %s: %r" % (
                            turn * 3, "up" if lines > 0 else "back down", line.strip()))
                        return
                    self.drive("wheel", pid, lines)
                    time.sleep(0.05)
            require(time.monotonic() < end, "not in the history of the terminal: " + text)

    def ask_about_program(self, pid, seconds=120):
        """The question names the program. The terminal behind it also shows the word, but never in this form."""
        title = self.see(pid, "Encerrar tudo e atualizar?", seconds)
        named = [line.strip() for line in self.screen(pid).splitlines() if line.strip().startswith('AXStaticText ["sleep, ')]
        require(len(named) == 1, "the question does not name the program: %s" % named)
        say("  question: %s %s" % (title, named[0]))

    def saved_text(self):
        return b"".join(file.read_bytes() for file in sorted((BASE / "service/text").glob("*")) if file.is_file())

    def press(self, pid, label, seconds=15):
        self.drive("press", pid, seconds, label)

    def menu(self, pid, title, seconds=15):
        self.drive("menu", pid, seconds, title)

    def see_any(self, pid, texts, seconds=60):
        def look():
            screen = self.screen(pid)
            return next((text for text in texts if text in screen), None)
        return until(seconds, " / ".join(texts), look, pause=0.3)

    def command(self, pid, line):
        """Types it in the only terminal, which takes most of the window."""
        self.drive("front", pid)
        self.drive("click", pid, 0.5, 0.5)
        time.sleep(0.5)
        self.drive("type", line)
        self.drive("key", "return")

    def mark(self, pid, name):
        """What the shell answers is not what was typed, so finding it proves that the shell ran."""
        self.command(pid, "echo %s-$((40+2))" % name)
        self.see(pid, name + "-42", 20)

    def program(self, pid):
        self.command(pid, "sleep 31415")
        found = until(15, "the program in the terminal",
                      lambda: run("/usr/bin/pgrep", "-f", "^sleep 31415$", check=False).split())
        require(len(found) == 1, "more than one program from the terminal")
        return int(found[0])

    # From one case to the next

    def launch(self):
        run("/usr/bin/open", APP)
        return until(30, "Nexo to open", windows)[0]

    def quit(self):
        for pid in windows():
            try:
                self.menu(pid, "Encerrar Nexo", 5)
                end = time.monotonic() + 15
                while alive(pid) and time.monotonic() < end:
                    if "Encerrar tudo" in self.screen(pid):
                        self.press(pid, "Encerrar tudo", 3)
                    time.sleep(0.5)
            except Failure:
                pass
        until_gone = time.monotonic() + 10
        while (windows() or services() or installers()) and time.monotonic() < until_gone:
            time.sleep(0.2)
        left = windows() + services() + [pid for pid, _ in installers()]
        for pid in left:
            say("  (ended by the script, not by Nexo: process %d)" % pid)
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        run("/usr/bin/pkill", "-f", "^sleep 31415$", check=False)

    def install_old(self):
        if APP.exists():
            shutil.rmtree(APP)
        with Image(self.work / "old.dmg", self.work / "volume") as app:
            run("/usr/bin/ditto", app, APP)
        require(digest(APP) == self.old["digest"], "the installed app is not the one of the disk image")

    def data(self):
        """The projects and what is on the canvas of each one."""
        listed = json.loads((BASE / "workspaces.json").read_text())["workspaces"]
        layouts = {file.name: json.loads(file.read_text()).get("nodes") for file in sorted((BASE / "projects").glob("*.json"))}
        return {"projects": sorted((item["id"], item["folder"]) for item in listed), "layouts": layouts}

    def copy_data(self, source, target):
        shutil.rmtree(target, ignore_errors=True)

        def sockets(folder, names):
            return [name for name in names if stat.S_ISSOCK(os.lstat(os.path.join(folder, name)).st_mode)]
        shutil.copytree(source, target, symlinks=True, ignore=sockets)

    def prepare(self):
        """The first use of the old version: a project and a terminal with something in it."""
        self.quit()
        for folder in (BASE, CACHE, PROJECT):
            shutil.rmtree(folder, ignore_errors=True)
        run("/usr/bin/defaults", "delete", "local.nexo.desktop", check=False)
        PROJECT.mkdir()
        # Without it zsh asks a new user what to do.
        (HOME / ".zshrc").touch()
        self.serve("good.xml")
        self.install_old()
        pid = self.launch()
        self.open_project(pid)
        self.see(pid, "Buscar atualizações automaticamente?", 40)
        self.press(pid, "Só pelo menu")
        self.press(pid, "Criar")
        self.press(pid, "Terminal")
        time.sleep(0.5)
        say("  " + self.drive("drag", pid, 0.2, 0.2, 0.9, 0.85).strip())
        time.sleep(3)
        self.mark(pid, "before")
        time.sleep(2)
        self.quit()
        self.copy_data(BASE, self.work / "baseline")
        require(len(self.data()["projects"]) == 1, "the project was not saved")
        require(any(self.data()["layouts"].values()), "the terminal was not saved")

    def open_project(self, pid):
        for attempt in (1, 2, 3):
            try:
                self.menu(pid, "Abrir pasta…")
                until(15, "the panel of folders", lambda: "AXSheet" in self.screen(pid))
                self.drive("front", pid)
                self.drive("key", "go-to-folder")
                time.sleep(1.5)
                self.drive("type", str(PROJECT))
                time.sleep(1)
                self.drive("key", "return")
                time.sleep(1.5)
                if "AXSheet" in self.screen(pid):
                    self.press(pid, "Abrir", 5)
                until(10, "the project to be saved", (BASE / "workspaces.json").exists)
                return
            except Failure as failure:
                say("  opening the project, try %d: %s" % (attempt, failure))
                print(self.screen(pid)[-3000:])
        raise Failure("the project did not open")

    def begin(self, feed="good.xml", limit=0):
        """The old version, open, with its project and its terminal as `prepare` left them."""
        self.quit()
        self.copy_data(self.work / "baseline", BASE)
        shutil.rmtree(CACHE, ignore_errors=True)
        run("/usr/bin/defaults", "delete", "local.nexo.desktop", "updates.receipt", check=False)
        self.serve(feed, limit)
        self.install_old()
        pid = self.launch()
        self.see(pid, "before-42", 40)
        return pid

    def offer(self, pid):
        """Looks for a new version by the menu, and gets to the question about it."""
        # A change of the last three seconds holds an update back.
        time.sleep(4)
        self.menu(pid, SEARCH)
        self.see(pid, "Nexo %s disponível" % self.new["version"], 45)

    def unchanged(self, pid, *others):
        require(windows() == [pid], "the window is not the same one: %s" % windows())
        require(all(alive(other) for other in others), "a program or the service ended")
        require(digest(APP) == self.old["digest"], "the installed app changed")

    def updated(self, before):
        """The new window, after the old one left by itself."""
        until(120, "the old window to leave", lambda: not alive(before), pause=0.05)
        left = time.monotonic()
        pid = until(90, "the new version to open by itself",
                    lambda: [pid for pid in windows() if pid != before], pause=0.05)[0]
        say("  %.1f s from the old window to the new one" % (time.monotonic() - left))
        say("  notice: " + self.see(pid, "O Nexo foi atualizado para a versão %s." % self.new["version"], 40))
        return pid

    def check_new(self, pid, service):
        require(version() == (self.new["version"], self.new["build"]), "installed: %s" % (version(),))
        require(digest(APP) == self.new["digest"], "the installed app is not exactly the one of the disk image")
        run("/usr/bin/codesign", "--verify", "--strict", "--deep", APP)
        signature = subprocess.run(["/usr/bin/codesign", "-dv", "--verbose=4", str(APP)], capture_output=True, text=True).stderr
        require(AUTHORITY in signature, "not signed by the certificate of the rehearsal")
        until(30, "the installer to end", lambda: not installers())
        time.sleep(5)
        require(windows() == [pid], "not exactly one Nexo: %s" % windows())
        require(not alive(service), "the service of the old version is still running")
        running = services()
        require(len(running) == 1, "services running: %s" % running)
        say("  installed %s (%s), one window, one new service, valid signature" % version())


# The cases


def full_update(lab):
    pid = lab.begin()
    lab.mark(pid, "again")
    service, before = services(), lab.data()
    require(len(service) == 1, "services before: %s" % service)
    lab.offer(pid)
    with Watch() as watch:
        lab.press(pid, "Atualizar")
        new = lab.updated(pid)
    say("  on the disk: " + " -> ".join(watch.disk))
    require(watch.disk == [lab.old["version"], lab.new["version"]], "the app was not replaced in one step")
    lab.check_new(new, service[0])
    lab.recall(new, "before-42")
    lab.recall(new, "again-42")
    saved = lab.saved_text()
    require(b"before-42" in saved and b"again-42" in saved, "the text of before is not on the disk")
    require(lab.data() == before, "the projects or the canvas are not the same")
    lab.mark(new, "after")
    say("  same project, same canvas, text of before, and the terminal takes commands")
    say("  " + run("/bin/bash", ROOT / "scripts/check-protection.sh", APP, timeout=300).strip().replace("\n", " | "))


def tampered_image(lab):
    pid = lab.begin("bad-image.xml")
    program, service = lab.program(pid), services()[0]
    start = len(lab.requests())
    lab.offer(pid)
    with Watch() as watch:
        lab.press(pid, "Atualizar")
        say("  notice: " + lab.see(pid, "Não foi possível preparar o Nexo", 120))
    lab.unchanged(pid, program, service)
    asked = [line for line in lab.requests()[start:] if line.startswith("/tampered.dmg 200 ")]
    require(asked and int(asked[-1].split()[2]) == (lab.site / "tampered.dmg").stat().st_size, "the whole image was not downloaded")
    require("Autoupdate" not in watch.programs, "the installer started")
    lab.press(pid, "Ver detalhes")
    say("  question: " + lab.see(pid, "O pacote não passou na conferência", 10))
    lab.press(pid, "Agora não")
    lab.unchanged(pid, program, service)
    say("  downloaded whole and refused; no installer; same window, service and program")


def refused_feeds(lab):
    pid = lab.begin()
    for feed in ("edited.xml", "other-key.xml", "unsigned.xml"):
        lab.serve(feed)
        start = len(lab.requests())
        time.sleep(7)  # Until the notice of the one before is gone.
        lab.menu(pid, SEARCH)
        seen = lab.see_any(pid, (OFFLINE, "O Nexo já está na versão mais nova", "disponível"))
        asked = lab.requests()[start:]
        say("  %s: %s %s" % (feed, seen, asked))
        require(any(line.startswith("/appcast.xml 200 ") for line in asked), "the feed was not read")
        require(not any(".dmg" in line for line in asked), "an image was asked for")
        require(seen == OFFLINE, "%s was not refused" % feed)
    lab.unchanged(pid)
    lab.serve("good.xml")
    lab.offer(pid)
    lab.press(pid, "Depois")
    say("  control: the good feed is offered by the same window")


def nothing_newer(lab):
    pid = lab.begin()
    for feed in ("same.xml", "older.xml"):
        lab.serve(feed)
        start = len(lab.requests())
        time.sleep(7)
        lab.menu(pid, SEARCH)
        seen = lab.see_any(pid, ("O Nexo já está na versão mais nova, a %s." % lab.old["version"], OFFLINE, "disponível"))
        asked = lab.requests()[start:]
        say("  %s: %s %s" % (feed, seen, asked))
        require(any(line.startswith("/appcast.xml 200 ") for line in asked), "the feed was not read")
        require(seen.startswith("O Nexo já está"), "%s was not taken as nothing new" % feed)
        require(not any(".dmg" in line for line in asked), "an image was asked for")
    lab.unchanged(pid)
    lab.serve("good.xml")
    lab.offer(pid)
    lab.press(pid, "Depois")
    say("  control: the newer version is offered by the same window")


def busy_terminal(lab):
    pid = lab.begin()
    program, service = lab.program(pid), services()[0]
    lab.offer(pid)
    lab.press(pid, "Atualizar")
    lab.ask_about_program(pid)
    lab.press(pid, "Depois")
    time.sleep(5)
    lab.unchanged(pid, program, service)
    offer = "Atualizar para o Nexo %s…" % lab.new["version"]
    lab.drive("has-menu", pid, 5, offer)
    say("  Depois: same window, service, program and app; the menu still offers it")
    lab.menu(pid, offer)
    lab.see(pid, "Nexo %s disponível" % lab.new["version"], 15)
    lab.press(pid, "Atualizar")
    lab.see(pid, "Encerrar tudo e atualizar?", 60)
    lab.press(pid, "Encerrar tudo e atualizar")
    new = lab.updated(pid)
    lab.check_new(new, service)
    require(not alive(program), "the program outlived the update")
    lab.recall(new, "before-42")
    require(b"before-42" in lab.saved_text(), "the text of before is not on the disk")
    say("  Encerrar tudo e atualizar: updated, and the program ended")


def cancelled_download(lab):
    pid = lab.begin(limit=300_000)
    service = services()[0]
    lab.offer(pid)
    lab.press(pid, "Atualizar")
    say("  notice: " + lab.see(pid, " MB", 30))
    lab.press(pid, "Cancelar")
    until(10, "the updater to end", lambda: not installers())
    lab.unchanged(pid, service)
    lab.drive("has-menu", pid, 5, SEARCH)
    lab.serve("good.xml")
    lab.offer(pid)
    lab.press(pid, "Depois")
    left = [str(path.relative_to(DOWNLOADS)) for path in DOWNLOADS.rglob("*")] if DOWNLOADS.exists() else []
    require(not left, "left behind: %s" % left)
    say("  cancelled halfway: no updater, no leftover, same window and app, and it can be offered again")


def lost_window(lab):
    """The window dies after the terminals ended. The update may finish or not, but the app is whole and tells which."""
    done = "O Nexo foi atualizado para a versão %s." % lab.new["version"]
    failed = "Não foi possível instalar o Nexo %s." % lab.new["version"]
    offer = "Atualizar para o Nexo %s…" % lab.new["version"]
    for delay in (0, 0.8, 1.6):
        pid = lab.begin()
        time.sleep(8)  # A window that dies soon after it opens is another question.
        lab.offer(pid)
        opened = notice = None
        with Watch() as watch:
            lab.press(pid, "Atualizar")
            until(120, "the installer to start",
                  lambda: any(name == "Autoupdate" for _, name in installers()) or not alive(pid), pause=0.01)
            time.sleep(delay)
            in_time = alive(pid)
            if in_time:
                os.kill(pid, signal.SIGKILL)
            require(in_time or delay > 0, "the window had already left, so this proved nothing")
            end, quiet = time.monotonic() + 90, None
            # Until nothing of the installer is seen for some seconds. A window that opens by itself shows its notice only briefly.
            while quiet is None or time.monotonic() < quiet + 4:
                require(time.monotonic() < end, "the installer did not end: %s" % installers())
                if opened is None:
                    opened = next((other for other in windows() if other != pid), None)
                    if opened is not None:
                        notice = lab.see_any(opened, (done, failed), 40)
                quiet = None if installers() else quiet or time.monotonic()
                time.sleep(0.1)
        disk = whole_app(lab)
        replaced = disk == lab.new["version"]
        say("  %.1f s after the installer started: %s; the update %s; on the disk: %s" % (
            delay, "window killed" if in_time else "the window had left by itself",
            "FINISHED" if replaced else "DID NOT HAPPEN", " -> ".join(watch.disk)))
        require(len(windows()) <= 1, "more than one Nexo: %s" % windows())
        say("    opened by itself: %s" % (opened is not None))
        if opened is None:
            opened = lab.launch()
            notice = lab.see_any(opened, (done, failed), 40)
        say("    notice: " + notice)
        require(notice == (done if replaced else failed), "the notice is not the one of the installed version")
        lab.recall(opened, "before-42")
        time.sleep(3)
        require(windows() == [opened], "not exactly one Nexo: %s" % windows())
        require(len(services()) == 1, "services running: %s" % services())
        require(not installers(), "an installer is running: %s" % installers())
        if replaced:
            time.sleep(4)  # Until the notice is gone.
            lab.menu(opened, SEARCH)
            say("    next search: " + lab.see(opened, "O Nexo já está na versão mais nova, a %s." % disk, 45))
        else:
            lab.menu(opened, "Ver problema da atualização…")
            lab.press(opened, "Agora não")
            lab.menu(opened, offer)
            say("    offered again: " + lab.see(opened, "Nexo %s disponível" % lab.new["version"], 15))
            lab.press(opened, "Depois")


def lost_question(lab):
    """The window dies while it asks about the running programs, before anything ended."""
    pid = lab.begin()
    program, service = lab.program(pid), services()[0]
    time.sleep(8)
    lab.offer(pid)
    with Watch() as watch:
        lab.press(pid, "Atualizar")
        lab.ask_about_program(pid)
        require([name for _, name in installers()] == ["NexoUpdater"], "running before the answer: %s" % installers())
        os.kill(pid, signal.SIGKILL)
        until(15, "the updater to end", lambda: not installers())
        time.sleep(5)
    require("Autoupdate" not in watch.programs and not installers(), "the installer started")
    require(watch.disk == [lab.old["version"]] and digest(APP) == lab.old["digest"], "the installed app changed")
    require(not windows(), "Nexo opened by itself")
    require(alive(program) and services() == [service], "the program or the service ended")
    left = [str(path.relative_to(DOWNLOADS)) for path in DOWNLOADS.rglob("*")] if DOWNLOADS.exists() else []
    require(not left, "left behind: %s" % left)
    say("  no installer, no leftover, same app; the service and the program go on")
    pid = lab.launch()
    lab.recall(pid, "before-42")
    require(windows() == [pid] and alive(program) and services() == [service], "the program or the service did not survive")
    lab.offer(pid)
    lab.press(pid, "Depois")
    say("  opened again: same service and program, and the update is offered")


def whole_app(lab):
    found = digest(APP)
    require(found in (lab.old["digest"], lab.new["digest"]), "the installed app is neither version")
    run("/usr/bin/codesign", "--verify", "--strict", "--deep", APP)
    return version()[0]


def reopened(lab):
    """The person opens Nexo again while it is being replaced."""
    failures = []
    for delay in (0, 0.1, 0.3, 0.8):
        try:
            reopen_after(lab, delay)
            say("    after %.1f s: PASS" % delay)
        except Failure as failure:
            say("    after %.1f s: FAIL: %s" % (delay, failure))
            explain(lab)
            failures.append("after %.1f s: %s" % (delay, failure))
    require(not failures, "; ".join(failures))


def reopen_after(lab, delay):
    pid = lab.begin()
    lab.offer(pid)
    with Watch() as watch:
        lab.press(pid, "Atualizar")
        until(120, "the old window to leave", lambda: not alive(pid), pause=0.002)
        time.sleep(delay)
        opened = subprocess.run(["/usr/bin/open", str(APP)], capture_output=True, text=True)
        until(90, "the installer to end", lambda: not installers())
        time.sleep(4)
    require(all(seen in (lab.old["version"], lab.new["version"]) for seen in watch.disk),
            "seen on the disk: %s" % watch.disk)
    disk, open_windows = whole_app(lab), windows()
    say("  after %.1f s: open gave %d; on the disk: %s; windows: %d" % (
        delay, opened.returncode, " -> ".join(watch.disk), len(open_windows)))
    require(len(open_windows) <= 1, "more than one Nexo")
    if not open_windows:
        say("    nothing was open in the end; opening again")
        open_windows = [lab.launch()]
    program = run("/usr/sbin/lsof", "-a", "-p", open_windows[0], "-d", "txt", "-Fin", check=False)
    inode = os.stat(APP / "Contents/MacOS/Nexo").st_ino
    same = re.search(r"^i%d$" % inode, program, re.M) is not None
    say("    the open window is the program on the disk (%s): %s" % (disk, same))
    lab.recall(open_windows[0], "before-42")
    require(same, "the open window is of a version that is no longer on the disk")


CASES = [
    ("a", "complete update", full_update),
    ("b", "tampered disk image", tampered_image),
    ("c", "tampered, badly signed and unsigned feeds", refused_feeds),
    ("d", "same or older version", nothing_newer),
    ("e", "terminal running something", busy_terminal),
    ("f1", "cancelled during the download", cancelled_download),
    ("f2", "window lost after the terminals ended", lost_window),
    ("f3", "opened again during the replacement", reopened),
    ("f4", "window lost at the question", lost_question),
]


def explain(lab):
    print("--- processes\n" + "\n".join("%d %s" % item for item in parse_processes(
        run("/bin/ps", "-axww", "-o", "pid=,comm=")) if "exo" in item[1] or "pdate" in item[1]))
    for pid in windows():
        try:
            print("--- window %d\n%s" % (pid, lab.screen(pid)[-6000:]))
        except (Failure, subprocess.SubprocessError) as error:
            print("--- window %d: %s" % (pid, error))
    print("--- requests\n" + "\n".join(lab.requests()[-12:]))
    log = run("/usr/bin/log", "show", "--last", "3m", "--style", "compact", "--predicate",
              'process == "NexoUpdater" OR process == "Autoupdate" OR (process == "Updater" AND sender CONTAINS "Sparkle")',
              check=False, timeout=120)
    kept = [line[:400] for line in log.splitlines() if "org.sparkle-project" in line]
    print("--- log\n" + "\n".join(kept[-60:]), flush=True)


def main():
    if os.environ.get("GITHUB_ACTIONS") != "true" or sys.platform != "darwin":
        sys.exit("update-cases: only on a disposable CI runner")
    lab, chosen, results = Lab(sys.argv[1]), sys.argv[2:], []
    images = mounted()
    say("disk images mounted before: %d" % len(images))
    say("old %(version)s (%(build)s)" % lab.old + ", new %(version)s (%(build)s)" % lab.new)
    for name, title, case in [("0", "first use of the old version", Lab.prepare)] + CASES:
        if name != "0" and chosen and name not in chosen:
            continue
        say("== %s: %s" % (name, title))
        start = time.monotonic()
        try:
            case(lab)
            until(15, "no disk image left mounted", lambda: not mounted() - images, pause=1)
            result = "PASS"
        except Exception as error:  # One case never hides the next ones.
            result = "FAIL: %s" % error
            if not isinstance(error, Failure):
                traceback.print_exc()
            say("  " + result)
            try:
                explain(lab)
            except Exception as problem:
                say("  could not explain: %s" % problem)
        results.append((name, title, result, time.monotonic() - start))
        say("== %s: %s" % (name, result))
        if name == "0" and result != "PASS":
            break
    lab.quit()
    after = mounted()
    say("disk images mounted after: %d" % len(after))
    left = after - images
    results.append(("-", "disk images left mounted: %d" % len(left), "FAIL: %s" % left if left else "PASS", 0))
    print("\nRESULTS")
    for name, title, result, seconds in results:
        print("%-3s %-45s %4d s  %s" % (name, title, seconds, result))
    sys.exit(0 if all(result == "PASS" for _, _, result, _ in results) else 1)


if __name__ == "__main__":
    main()
