"""Classic Windows 2000 style front end: a grid of anime, one screen per title, and the downloads."""
import queue
import re
import sys
import threading
import time
from pathlib import Path
from urllib.parse import urlsplit

from PySide6.QtCore import QObject, QPoint, QRect, QSettings, QSize, Qt, QTimer, QUrl, Signal
from PySide6.QtGui import QColor, QDesktopServices, QFont, QPalette, QPixmap
from PySide6.QtWidgets import (
    QAbstractItemView, QApplication, QComboBox, QDialog, QFileDialog, QFrame, QHBoxLayout, QHeaderView,
    QLabel, QLineEdit, QListWidget, QListWidgetItem, QMainWindow, QMenu, QMessageBox, QProgressBar, QPushButton,
    QSizePolicy, QStackedWidget, QStyle, QStyledItemDelegate, QStyleOptionProgressBar, QStyleOptionViewItem,
    QToolButton, QTreeWidget, QTreeWidgetItem, QVBoxLayout, QWidget,
)

from . import hls
from .scraper import Anikoto, Result, brief, clean_name, pick_variant, size_name

APP = "Anikoto Downloader"
EP, TITLE, STATE = range(3)                  # episode list columns
INDEX = Qt.ItemDataRole.UserRole             # EP column: index into anime.episodes
PERCENT = Qt.ItemDataRole.UserRole           # STATE column: 0-100 draws a bar, None plain text
PATH = Qt.ItemDataRole.UserRole + 1          # STATE column: saved file
CARD = Qt.ItemDataRole.UserRole              # grid items: the Entry or Download shown
CHECKED, UNCHECKED = Qt.CheckState.Checked, Qt.CheckState.Unchecked
PROBE_AHEAD, PROBE_WORKERS = 12, 4           # top results whose resolutions are checked unasked
POSTER_WORKERS = 6
AT_ONCE = 3                                  # episodes downloading at once, across every anime
PHONE_WIDTH, CARD_WIDTH = 600, 150           # narrower grids hold 3 across, wider as many as fit
HOLD_MS = 500                                # a press this long on a cover enlarges it
BROWSE, DETAIL, DOWNLOADS = range(3)         # screens


def classic(app):
    """Qt's built-in 'Windows' style with the Windows 2000 3D-face palette and Tahoma 8pt."""
    app.setStyle("Windows")
    R, G = QPalette.ColorRole, QPalette.ColorGroup
    face, gray, white, black = QColor("#d4d0c8"), QColor("#808080"), QColor("#ffffff"), QColor("#000000")
    palette = QPalette()
    for role, color in {
        R.Window: face, R.Button: face, R.Midlight: face, R.AlternateBase: face,
        R.Light: white, R.Mid: QColor("#a0a0a0"), R.Dark: gray, R.Shadow: QColor("#404040"),
        R.Base: white, R.Text: black, R.WindowText: black, R.ButtonText: black, R.BrightText: white,
        R.Highlight: QColor("#0a246a"), R.HighlightedText: white, R.PlaceholderText: gray,
        R.ToolTipBase: QColor("#ffffe1"), R.ToolTipText: black, R.Link: QColor("#0000ff"),
    }.items():
        palette.setColor(role, color)
    for role in (R.Text, R.WindowText, R.ButtonText):
        palette.setColor(G.Disabled, role, gray)
    palette.setColor(G.Disabled, R.Base, face)
    palette.setColor(G.Inactive, R.Highlight, face)       # unfocused selection goes gray, as in Win2k
    palette.setColor(G.Inactive, R.HighlightedText, black)
    app.setPalette(palette)
    font = QFont()
    font.setFamilies(["Tahoma", "MS Shell Dlg 2", "Liberation Sans", "DejaVu Sans"])
    font.setPointSize(8)
    app.setFont(font)


def default_folder():
    for name in ("Videos", "Downloads"):
        if (Path.home() / name).is_dir():
            return str(Path.home() / name)
    return str(Path.home())


def quality_name(height):
    return f"{height}p" if height else "Best"


class RowDelegate(QStyledItemDelegate):
    """A little more air per row than Qt's default, like Win2k list views."""

    def sizeHint(self, option, index):
        size = super().sizeHint(option, index)  # uniform rows take this height for the whole list
        size.setHeight(size.height() + 4)
        return size


class ProgressDelegate(RowDelegate):
    """Draws the status cell as a native (chunked, textless) progress bar plus a percentage."""

    def paint(self, painter, option, index):
        value = index.data(PERCENT)
        if value is None:
            return super().paint(painter, option, index)
        style = option.widget.style()
        style.drawPrimitive(QStyle.PrimitiveElement.PE_PanelItemViewItem, option, painter, option.widget)
        text_width = option.fontMetrics.horizontalAdvance("100%") + 6
        bar = QStyleOptionProgressBar()
        bar.initFrom(option.widget)
        bar.rect = option.rect.adjusted(2, 3, -text_width, -3)
        bar.minimum, bar.maximum, bar.progress = 0, 100, value
        bar.state = QStyle.StateFlag.State_Enabled | QStyle.StateFlag.State_Horizontal
        style.drawControl(QStyle.ControlElement.CE_ProgressBar, bar, painter, option.widget)
        selected = option.state & QStyle.StateFlag.State_Selected
        painter.setPen(option.palette.color(QPalette.ColorRole.HighlightedText if selected else QPalette.ColorRole.Text))
        painter.drawText(option.rect.adjusted(0, 0, -3, 0),
                         Qt.AlignmentFlag.AlignRight | Qt.AlignmentFlag.AlignVCenter, f"{value}%")


def key_of(url):
    """The same anime, whichever mirror or episode link led to it."""
    path = urlsplit(url if "://" in url else "https://" + url).path
    return re.sub(r"/ep-[^/]*$", "", path)


def columns_for(width):
    return 3 if width < PHONE_WIDTH else max(3, width // CARD_WIDTH)


def show_poster(parent, title, data):
    """The cover, as large as fits comfortably on the screen."""
    pixmap = QPixmap()
    if not data or not pixmap.loadFromData(data):
        return
    screen = parent.screen().availableGeometry()
    height = min(int(screen.height() * 0.8), 720)
    dialog = QDialog(parent)
    dialog.setWindowTitle(title)
    label = QLabel(alignment=Qt.AlignmentFlag.AlignCenter)
    label.setFrameShape(QFrame.Shape.Panel)
    label.setFrameShadow(QFrame.Shadow.Sunken)
    label.setPixmap(pixmap.scaled(QSize(int(screen.width() * 0.8), height), Qt.AspectRatioMode.KeepAspectRatio,
                                  Qt.TransformationMode.SmoothTransformation))
    close = QPushButton("Close")
    close.clicked.connect(dialog.accept)
    layout = QVBoxLayout(dialog)
    layout.addWidget(label)
    layout.addWidget(close, 0, Qt.AlignmentFlag.AlignCenter)
    dialog.setAttribute(Qt.WidgetAttribute.WA_DeleteOnClose)
    dialog.open()


class Entry:
    """A search result and what has been learned about it so far."""

    def __init__(self, result):
        self.result = result
        self.anime = None
        self.heights = []
        self.poster = None  # image bytes
        self.state = ""     # "" not loaded, "loading", "done"; claimed under Window.claim
        self.error = ""
        self.sizes = {}     # height -> estimated bytes per episode, None while being worked out

    @property
    def title(self):
        return self.anime.title if self.anime else self.result.title

    def card(self):
        r = self.result
        dub = r.dub or (str(sum(e.dub for e in self.anime.episodes)) if self.anime else "")
        meta = " · ".join(filter(None, [r.kind, f"Dub {dub}" if dub else ""]))
        res = " · ".join(map(quality_name, self.heights)) or ("…" if self.state == "loading" else "")
        return self.title, "\n".join(filter(None, [meta, res])), self.poster, None


class Download(QObject):
    """One anime's batch. It runs on its own thread whichever screen is showing."""
    row_changed = Signal(int, str, object, str, str)  # episode, text, percent or None, tooltip, saved path
    stepped = Signal(int, float, float)               # job number, fraction of it, bytes/s
    ended = Signal(int, int, bool)                    # saved, failed, stopped
    changed = Signal(object, int)                     # this Download, episode row or -1

    def __init__(self, site, slots, entry, jobs, height, folder):
        super().__init__()
        self.site, self.slots, self.entry, self.jobs = site, slots, entry, jobs
        self.anime, self.height, self.folder = entry.anime, height, folder
        self.cancel = threading.Event()
        self.rows = {row: ("Queued", None, "", "") for row, _ in jobs}  # text, percent, tooltip, path
        self.done, self.overall, self.running = 0, 0.0, True
        self.message = "Starting…"
        self.row_changed.connect(self.on_row)
        self.stepped.connect(self.on_step)
        self.ended.connect(self.on_end)
        self.worker = threading.Thread(target=self.run, daemon=True)

    def card(self):
        status = f"{self.done} of {len(self.jobs)} done" if self.running else self.message
        return self.anime.title, status, self.entry.poster, int(self.overall * 100) if self.running else None

    def stop(self):
        self.cancel.set()
        self.message = "Stopping…"
        self.changed.emit(self, -1)

    def on_row(self, row, text, percent, tip, path):
        self.rows[row] = (text, percent, tip, path)
        if text in ("Done", "Failed"):
            self.done += 1
            self.overall = self.done / len(self.jobs)
        self.changed.emit(self, row)

    def on_step(self, n, fraction, speed):
        self.overall = (n - 1 + fraction) / len(self.jobs)
        if not self.cancel.is_set():
            rate = f"  ·  {speed / 1e6:.1f} MB/s" if speed else ""
            self.message = f"Episode {n} of {len(self.jobs)}{rate}"
        self.changed.emit(self, -1)

    def on_end(self, saved, failed, stopped):
        self.running = False
        for row, state in self.rows.items():
            if state[0] == "Queued":
                self.rows[row] = ("", None, "", "")
                self.changed.emit(self, row)
        self.message = ",  ".join(filter(None, [f"{saved} saved", failed and f"{failed} failed",
                                                stopped and "stopped"]))
        self.changed.emit(self, -1)

    def wait_for_slot(self):
        while not self.cancel.is_set():
            if self.slots.acquire(timeout=0.3):
                return True
        return False

    def run(self):
        anime, cancel = self.anime, self.cancel
        saved = failed = 0
        show = clean_name(anime.title)
        width = max(len(e.num) for e in anime.episodes)  # zero-pad so files sort
        for n, (row, ep) in enumerate(self.jobs, 1):
            if cancel.is_set():
                break
            name = " - ".join(filter(None, [show, ep.num.zfill(width), clean_name(ep.title)]))
            path = self.folder / show / f"{name}.mp4"
            if path.exists():
                saved += 1
                self.row_changed.emit(row, "Done", None, str(path), str(path))
                continue
            if not self.wait_for_slot():
                break
            self.row_changed.emit(row, "Resolving…", None, "", "")
            self.stepped.emit(n, 0.0, 0.0)
            started, shown = 0.0, -1

            def progress(done, total, size):
                nonlocal shown
                percent = done * 100 // total
                if percent != shown:
                    shown = percent
                    self.row_changed.emit(row, f"{percent}%", percent, "", "")
                    self.stepped.emit(n, done / total, size / max(time.monotonic() - started, 0.001))

            try:
                stream = self.site.dub_stream(anime, ep, self.height)
                path.parent.mkdir(parents=True, exist_ok=True)
                started = time.monotonic()  # speed excludes resolving
                hls.download(pick_variant(stream.variants, self.height), stream.referer, str(path), progress, cancel)
            except hls.Cancelled:
                self.row_changed.emit(row, "Stopped", None, "", "")
                break
            except Exception as e:
                failed += 1
                self.row_changed.emit(row, "Failed", None, brief(e), "")
                continue
            finally:
                self.slots.release()
            saved += 1
            self.row_changed.emit(row, "Done", None, str(path), str(path))
        self.ended.emit(saved, failed, cancel.is_set())


class CardDelegate(QStyledItemDelegate):
    """A cover, two lines of title, and detail underneath."""

    def paint(self, painter, option, index):
        title, detail, poster, percent = index.data(CARD).card()
        style = option.widget.style()
        opt = QStyleOptionViewItem(option)
        self.initStyleOption(opt, index)
        opt.text = ""
        style.drawPrimitive(QStyle.PrimitiveElement.PE_PanelItemViewItem, opt, painter, opt.widget)
        box = option.rect.adjusted(4, 4, -4, -4)
        cover = QRect(box.x(), box.y(), box.width(), int(box.width() * 1.4))
        painter.save()
        painter.fillRect(cover, option.palette.color(QPalette.ColorRole.Window))
        pixmap = index.data(Qt.ItemDataRole.DecorationRole)
        if pixmap and not pixmap.isNull():
            scaled = pixmap.scaled(cover.size(), Qt.AspectRatioMode.KeepAspectRatioByExpanding,
                                   Qt.TransformationMode.SmoothTransformation)
            crop = QRect(QPoint((scaled.width() - cover.width()) // 2, (scaled.height() - cover.height()) // 2),
                         cover.size())
            painter.drawPixmap(cover, scaled, crop)
        painter.setPen(option.palette.color(QPalette.ColorRole.Dark))
        painter.drawRect(cover.adjusted(0, 0, -1, -1))
        if percent is not None:
            bar = QStyleOptionProgressBar()
            bar.initFrom(option.widget)
            bar.rect = QRect(cover.x() + 4, cover.bottom() - 18, cover.width() - 8, 14)
            bar.minimum, bar.maximum, bar.progress = 0, 100, percent
            bar.state = QStyle.StateFlag.State_Enabled | QStyle.StateFlag.State_Horizontal
            style.drawControl(QStyle.ControlElement.CE_ProgressBar, bar, painter, option.widget)
        selected = option.state & QStyle.StateFlag.State_Selected
        painter.setPen(option.palette.color(QPalette.ColorRole.HighlightedText if selected else QPalette.ColorRole.Text))
        line = option.fontMetrics.height()
        text = QRect(box.x(), cover.bottom() + 3, box.width(), line * 2)
        painter.setClipRect(text)
        painter.drawText(text, Qt.TextFlag.TextWordWrap, title)
        painter.setClipping(False)
        if not selected:
            painter.setPen(option.palette.color(QPalette.ColorRole.Dark))
        y = text.bottom() + 4
        for part in detail.split("\n")[:2]:
            shown = option.fontMetrics.elidedText(part, Qt.TextElideMode.ElideRight, box.width())
            painter.drawText(QRect(box.x(), y, box.width(), line), Qt.AlignmentFlag.AlignLeft, shown)
            y += line
        painter.restore()


class Grid(QListWidget):
    """Anime as a grid of covers. Click to open; hold (or right-click) to enlarge the cover."""
    opened = Signal(object)          # the Entry or Download clicked
    held = Signal(object)

    def __init__(self):
        super().__init__()
        self.setViewMode(QListWidget.ViewMode.IconMode)
        self.setMovement(QListWidget.Movement.Static)
        self.setResizeMode(QListWidget.ResizeMode.Adjust)
        self.setUniformItemSizes(True)
        self.setVerticalScrollMode(QAbstractItemView.ScrollMode.ScrollPerPixel)
        self.setHorizontalScrollBarPolicy(Qt.ScrollBarPolicy.ScrollBarAlwaysOff)
        self.setItemDelegate(CardDelegate(self))
        self.cell = QSize(CARD_WIDTH, 260)
        self._press = None           # where the button went down
        self._held = False
        self._timer = QTimer(self, singleShot=True, interval=HOLD_MS)
        self._timer.timeout.connect(self._hold)

    def add(self, thing):
        item = QListWidgetItem()
        item.setData(CARD, thing)
        item.setToolTip(thing.card()[0])
        item.setSizeHint(self.cell)
        self.addItem(item)
        self.refresh(thing)

    def refresh(self, thing):
        """Repaint the card showing `thing`, if this grid has one."""
        for i in range(self.count()):
            item = self.item(i)
            if item.data(CARD) is thing:
                title, _, poster, _ = thing.card()
                item.setToolTip(title)
                if poster and item.data(Qt.ItemDataRole.DecorationRole) is None:
                    pixmap = QPixmap()
                    if pixmap.loadFromData(poster):
                        item.setData(Qt.ItemDataRole.DecorationRole, pixmap)
        self.viewport().update()

    def resizeEvent(self, event):
        # measured without the scroll bar, so its coming and going can't make the columns flap
        width = self.width() - 2 * self.frameWidth() - self.style().pixelMetric(QStyle.PixelMetric.PM_ScrollBarExtent)
        cell = max((width - 4) // columns_for(width), 60)  # Qt wraps a row that only just fits
        size = QSize(cell, int((cell - 8) * 1.4) + 14 + 4 * self.fontMetrics().height())
        if size != self.cell:
            self.cell = size
            self.setGridSize(size)
            for i in range(self.count()):
                self.item(i).setSizeHint(size)
        super().resizeEvent(event)

    def mousePressEvent(self, event):
        item = self.itemAt(event.position().toPoint())
        self._press, self._held = None, False
        if item and event.button() == Qt.MouseButton.LeftButton:
            self._press = event.position().toPoint()
            self._timer.start()
        elif item and event.button() == Qt.MouseButton.RightButton:
            self.held.emit(item.data(CARD))
        super().mousePressEvent(event)

    def mouseMoveEvent(self, event):
        if self._press and (event.position().toPoint() - self._press).manhattanLength() > 10:
            self._timer.stop()
            self._press = None
        super().mouseMoveEvent(event)

    def mouseReleaseEvent(self, event):
        item = self.itemAt(event.position().toPoint())
        press, self._press = self._press, None
        self._timer.stop()
        super().mouseReleaseEvent(event)
        if press and item and not self._held and item is self.itemAt(press):
            self.opened.emit(item.data(CARD))

    def keyPressEvent(self, event):
        if event.key() in (Qt.Key.Key_Return, Qt.Key.Key_Enter) and self.currentItem():
            self.opened.emit(self.currentItem().data(CARD))
        else:
            super().keyPressEvent(event)

    def _hold(self):
        item = self._press and self.itemAt(self._press)
        if item:
            self._held = True
            self.held.emit(item.data(CARD))


class Cover(QLabel):
    """The small cover on an anime's screen; click to enlarge."""
    clicked = Signal()

    def mousePressEvent(self, event):
        self.clicked.emit()


class Events(QObject):
    """Worker threads -> GUI thread (signals are delivered queued).
    `gen` tags work from one search, so late answers to an older search are dropped."""
    searched = Signal(int, object)        # gen, [Result] or error text
    anime = Signal(object, object)        # Entry, Anime
    heights = Signal(object, list)        # Entry, heights so far, tallest first
    probed = Signal(object, str)          # Entry, error ("" when fine)
    poster = Signal(object, object)       # Entry, image bytes
    size = Signal(object, int, object)    # Entry, height, bytes or None


class Window(QMainWindow):
    def __init__(self):
        super().__init__()
        self.setWindowTitle(APP)
        self.setWindowIcon(self.style().standardIcon(QStyle.StandardPixmap.SP_ArrowDown))
        self.site = Anikoto()
        self.gen = 0          # bumped by every search
        self.entries = []     # one per card on the browse screen
        self.entry = None     # the anime whose screen is open
        self.downloads = {}   # key_of(url) -> Download
        self.slots = threading.Semaphore(AT_ONCE)
        self.claim = threading.Lock()
        self.back_to = BROWSE
        self.searching = False
        self.posters = queue.Queue()
        self.settings = QSettings("kotodl", "kotodl")

        self.events = Events()
        self.events.searched.connect(self.on_searched)
        self.events.anime.connect(self.on_anime)
        self.events.heights.connect(self.on_heights)
        self.events.probed.connect(self.on_probed)
        self.events.poster.connect(self.on_poster)
        self.events.size.connect(self.on_size)

        self.screens = QStackedWidget()
        self.screens.addWidget(self.browse_screen())
        self.screens.addWidget(self.anime_screen())
        self.screens.addWidget(self.downloads_screen())
        self.setCentralWidget(self.screens)

        self.message = QLabel()
        self.message.setSizePolicy(QSizePolicy.Policy.Ignored, QSizePolicy.Policy.Preferred)  # clip, don't widen
        self.bar = QProgressBar(textVisible=False, maximum=1000)
        self.bar.setFixedSize(150, 14)
        self.statusBar().addWidget(self.message, 1)
        self.statusBar().addPermanentWidget(self.bar)
        self.bar.hide()

        for _ in range(POSTER_WORKERS):
            threading.Thread(target=self._posters, daemon=True).start()

        self.resize(780, 680)
        if self.settings.value("geometry"):
            self.restoreGeometry(self.settings.value("geometry"))
        clip = QApplication.clipboard().text().strip()
        if re.match(r"(https?://)?(www\.)?anikoto\.\w+/watch/", clip):
            self.query.setText(clip)
            self.search()
        else:
            self.browse_picks()

    # -- screens -------------------------------------------------------------

    def screen_body(self, *rows):
        body = QWidget()
        layout = QVBoxLayout(body)
        layout.setContentsMargins(8, 8, 8, 6)
        layout.setSpacing(6)
        for row in rows:
            if isinstance(row, QHBoxLayout):
                layout.addLayout(row)
            else:
                layout.addWidget(row, 1 if isinstance(row, (Grid, QTreeWidget)) else 0)
        return body

    def downloads_button(self):
        button = QPushButton("Downloads")
        button.setAutoDefault(False)
        button.clicked.connect(self.show_downloads)
        return button

    def browse_screen(self):
        self.query = QLineEdit(placeholderText="Anime name or URL")
        self.query.returnPressed.connect(self.search)
        self.go = QPushButton("Search", default=True)
        self.go.clicked.connect(self.search)
        self.open_list = self.downloads_button()
        self.results = Grid()
        self.results.opened.connect(self.open)
        self.results.held.connect(lambda e: show_poster(self, e.title, e.poster))
        top = QHBoxLayout()
        top.addWidget(self.query, 1)
        top.addWidget(self.go)
        top.addWidget(self.open_list)
        return self.screen_body(top, self.results)

    def anime_screen(self):
        back = QPushButton("← Back")
        back.clicked.connect(self.go_back)
        self.cover = Cover()
        self.cover.setFrameShape(QFrame.Shape.Panel)
        self.cover.setFrameShadow(QFrame.Shadow.Sunken)
        self.cover.setFixedSize(60, 84)
        self.cover.setScaledContents(True)
        self.cover.setCursor(Qt.CursorShape.PointingHandCursor)
        self.cover.clicked.connect(lambda: show_poster(self, self.entry.title, self.entry.poster))
        self.name = QLabel(wordWrap=True)
        title_font = self.name.font()
        title_font.setBold(True)
        title_font.setPointSize(10)
        self.name.setFont(title_font)
        self.count = QLabel()
        info = QVBoxLayout()
        info.addStretch()
        info.addWidget(self.name)
        info.addWidget(self.count)
        info.addStretch()
        header = QHBoxLayout()
        header.addWidget(back)
        header.addWidget(self.cover)
        header.addLayout(info, 1)
        header.addWidget(self.downloads_button())

        self.list = QTreeWidget()
        self.list.setHeaderLabels(["#", "Title", "Status"])
        self.list.setRootIsDecorated(False)
        self.list.setUniformRowHeights(True)
        self.list.setSelectionMode(QAbstractItemView.SelectionMode.ExtendedSelection)
        self.list.setItemDelegate(RowDelegate(self.list))
        self.list.setItemDelegateForColumn(STATE, ProgressDelegate(self.list))
        self.list.setContextMenuPolicy(Qt.ContextMenuPolicy.CustomContextMenu)
        self.list.customContextMenuRequested.connect(self.menu)
        self.list.itemDoubleClicked.connect(self.play)
        self.list.itemChanged.connect(lambda _item, column: column == EP and self.show_size())
        columns = self.list.header()
        columns.setStretchLastSection(False)
        columns.setSectionResizeMode(EP, QHeaderView.ResizeMode.ResizeToContents)
        columns.setSectionResizeMode(TITLE, QHeaderView.ResizeMode.Stretch)
        columns.setSectionResizeMode(STATE, QHeaderView.ResizeMode.Fixed)
        columns.resizeSection(STATE, 120)

        self.size = QLabel()
        bold = self.size.font()
        bold.setBold(True)
        self.size.setFont(bold)

        self.quality = QComboBox(toolTip="Resolution")
        self.quality.setMinimumContentsLength(6)
        self.quality.activated.connect(self.pick_quality)
        self.folder = QLineEdit(self.settings.value("folder") or default_folder(), toolTip="Save to")
        self.folder.editingFinished.connect(lambda: self.settings.setValue("folder", self.folder.text()))
        self.browse = QToolButton(text="...", toolTip="Browse")
        self.browse.clicked.connect(self.choose)
        self.start = QPushButton("Download")
        self.start.setMinimumWidth(80)
        self.start.clicked.connect(self.toggle)
        bottom = QHBoxLayout()
        bottom.addWidget(self.quality)
        bottom.addWidget(self.folder, 1)
        bottom.addWidget(self.browse)
        bottom.addSpacing(12)
        bottom.addWidget(self.start)
        return self.screen_body(header, self.list, self.size, bottom)

    def downloads_screen(self):
        back = QPushButton("← Back")
        back.clicked.connect(self.go_back)
        self.clear = QPushButton("Clear finished")
        self.clear.clicked.connect(self.clear_finished)
        top = QHBoxLayout()
        top.addWidget(back)
        top.addStretch()
        top.addWidget(self.clear)
        self.batches = Grid()
        self.batches.opened.connect(lambda d: self.open(d.entry))
        self.batches.held.connect(lambda d: show_poster(self, d.anime.title, d.entry.poster))
        return self.screen_body(top, self.batches)

    # -- state ---------------------------------------------------------------

    def say(self, text):
        self.message.setText(text)
        self.message.setToolTip(text)

    def items(self):
        return [self.list.topLevelItem(i) for i in range(self.list.topLevelItemCount())]

    def download(self, entry=None):
        """The batch for `entry` (default: the open anime), or None."""
        entry = entry or self.entry
        return self.downloads.get(key_of(entry.result.url)) if entry else None

    def running(self):
        return [d for d in self.downloads.values() if d.running]

    def lock(self):
        for widget in (self.query, self.go):
            widget.setEnabled(not self.searching)
        busy = len(self.running())
        for screen in range(2):
            for button in self.screens.widget(screen).findChildren(QPushButton):
                if button.text().startswith("Downloads"):
                    button.setText(f"Downloads ({busy})" if busy else "Downloads")
        self.clear.setEnabled(len(self.downloads) > busy)
        download = self.download()
        running = bool(download and download.running)
        for widget in (self.folder, self.browse):
            widget.setEnabled(not running)
        self.quality.setEnabled(not running and self.quality.count() > 0)
        anime = self.entry and self.entry.anime
        has_dub = bool(anime and any(e.dub for e in anime.episodes))
        self.start.setEnabled(has_dub and not (running and download.cancel.is_set()))
        self.start.setText("Stop" if running else "Download")
        self.bar.setVisible(running and self.screens.currentIndex() == DETAIL)
        if running:
            self.bar.setValue(int(download.overall * 1000))

    def go_to(self, screen):
        self.screens.setCurrentIndex(screen)
        self.lock()

    def go_back(self):
        if self.screens.currentIndex() == DETAIL and self.back_to == DOWNLOADS:
            self.back_to = BROWSE
            self.show_downloads()
        else:
            self.go_to(BROWSE)
            self.say("Ready")

    # -- browse and search ----------------------------------------------------

    def browse_picks(self):
        """Random anime to fill the first screen."""
        self.begin("Finding something to watch…", lambda: self.site.browse(), "Welcome! Search, or pick one of these.")

    def search(self):
        text = self.query.text().strip()
        if not text:
            self.browse_picks()  # an empty box goes back to the welcome picks
        elif "://" in text or "/watch/" in text:  # a pasted watch link opens directly
            self.begin("Searching…", lambda: [Result(title=text, url=text)])
        else:
            self.begin("Searching…", lambda: self.site.search(text))

    def begin(self, busy, fetch, done=None):
        if self.searching:
            return
        self.gen += 1
        self.searching = True
        self.entries = []
        self.results.clear()
        while not self.posters.empty():
            self.posters.get_nowait()
        self.lock()
        self.say(busy)
        self.done_message = done

        def work(gen):
            try:
                self.events.searched.emit(gen, fetch())
            except Exception as e:
                self.events.searched.emit(gen, brief(e))

        threading.Thread(target=work, args=(self.gen,), daemon=True).start()

    def on_searched(self, gen, results):
        if gen != self.gen:
            return
        self.searching = False
        self.lock()
        if isinstance(results, str):
            self.say(results)
            return
        if not results:
            self.say("No English dub found")
            return
        self.entries = [Entry(r) for r in results]
        for entry in self.entries:
            self.results.add(entry)
            self.fetch_poster(entry)
        self.say(self.done_message or f"{len(results)} found")
        if not self.done_message:  # search results, not the welcome picks
            self.probe(gen, self.entries[:PROBE_AHEAD])

    def probe(self, gen, entries):
        """Check the top results' resolutions in the background, a few at a time."""
        todo = queue.Queue()
        for entry in entries:
            todo.put(entry)

        def work():
            while gen == self.gen:
                try:
                    entry = todo.get_nowait()
                except queue.Empty:
                    return
                self._load(entry)

        for _ in range(PROBE_WORKERS):
            threading.Thread(target=work, daemon=True).start()

    def _load(self, entry):
        """Fetch a result's episode list, then its resolutions (every dub server's, combined)."""
        with self.claim:
            if entry.state:
                return
            entry.state = "loading"
        try:
            anime = self.site.anime(entry.result.url)
        except Exception as e:
            entry.state = ""  # opening it again retries
            self.events.probed.emit(entry, brief(e))
            return
        self.events.anime.emit(entry, anime)
        first = next((e for e in anime.episodes if e.dub), None)
        heights, error = set(), "" if first else "No English dub"
        if first:
            try:
                for stream in self.site.dub_streams(anime, first):  # servers can offer different sets
                    heights |= stream.variants.keys()
                    self.events.heights.emit(entry, sorted(heights, reverse=True))
            except Exception as e:
                error = brief(e)  # keep "Best"; each episode is resolved again at download time
        entry.state = "done" if heights or not first else ""  # a failed check retries on reopening
        self.events.probed.emit(entry, error)

    def _posters(self):
        while True:
            entry, url = self.posters.get()
            try:
                self.events.poster.emit(entry, self.site.image(url))
            except Exception:
                pass

    def fetch_poster(self, entry):
        url = entry.result.poster or (entry.anime and entry.anime.poster)
        if url and entry.poster is None:
            self.posters.put((entry, url))

    def refresh(self, entry):
        """Something was learned about `entry`: update whatever shows it."""
        self.results.refresh(entry)
        download = self.download(entry)
        if download:
            self.batches.refresh(download)

    # -- an anime's screen ------------------------------------------------------

    def open(self, entry):
        download = self.download(entry)
        if download:
            entry = download.entry  # reopened from a new search: keep the one already loaded
        if self.screens.currentIndex() != DETAIL:
            self.back_to = self.screens.currentIndex()
        self.entry = entry
        self.list.clear()
        self.cover.clear()
        self.size.setText("")
        self.name.setText(entry.title)
        self.count.setText("")
        self.set_qualities()
        self.go_to(DETAIL)
        if entry.anime:
            self.show_anime()
        if entry.poster:
            self.show_cover()
        else:
            self.fetch_poster(entry)
        if not entry.state:
            threading.Thread(target=self._load, args=(entry,), daemon=True).start()
        self.say(download.message if download else "Ready" if entry.state == "done" else "Loading…")

    def show_anime(self):
        anime, download = self.entry.anime, self.download()
        self.list.blockSignals(True)
        self.list.clear()
        picked = {row for row, _ in download.jobs} if download and download.running else None
        rows = []
        for i, ep in enumerate(anime.episodes):
            item = QTreeWidgetItem([ep.num, ep.title or f"Episode {ep.num}", "" if ep.dub else "No dub"])
            item.setData(EP, INDEX, i)
            item.setTextAlignment(EP, Qt.AlignmentFlag.AlignRight | Qt.AlignmentFlag.AlignVCenter)
            wanted = ep.dub if picked is None else i in picked
            item.setCheckState(EP, CHECKED if wanted else UNCHECKED)
            item.setDisabled(not ep.dub)
            rows.append(item)
        self.list.addTopLevelItems(rows)
        if download:
            for row in download.rows:
                self.show_row(download, row)
        self.list.blockSignals(False)
        self.name.setText(anime.title)
        self.count.setText(f"{len(anime.episodes)} episodes  ·  {sum(e.dub for e in anime.episodes)} English dub")
        self.lock()  # downloading can start before the resolution check finishes
        self.show_size()

    def show_row(self, download, row):
        item = self.list.topLevelItem(row)
        text, percent, tip, path = download.rows[row]
        if path:
            try:
                text = f"Done  ·  {size_name(Path(path).stat().st_size)}"
            except OSError:
                pass
            item.setCheckState(EP, UNCHECKED)
        item.setText(STATE, text)
        item.setData(STATE, PERCENT, percent)
        item.setData(STATE, PATH, path or None)
        item.setToolTip(STATE, tip or path)

    def show_cover(self):
        pixmap = QPixmap()
        if pixmap.loadFromData(self.entry.poster):
            self.cover.setPixmap(pixmap)

    def set_qualities(self):
        download = self.download()
        self.quality.clear()
        for h in (self.entry.heights if self.entry else []) or [0]:
            self.quality.addItem(quality_name(h), h)
        wanted = download.height if download and download.running else int(self.settings.value("quality", 0))
        self.quality.setCurrentIndex(max(self.quality.findData(wanted), 0))

    def pick_quality(self):
        self.settings.setValue("quality", self.quality.currentData())
        self.show_size()

    def show_size(self):
        """What the checked episodes will take up, working it out first if need be."""
        entry = self.entry
        if not entry or not entry.anime:
            return
        first = next((e for e in entry.anime.episodes if e.dub), None)
        if first is None:
            self.size.setText("")
            return
        height = self.quality.currentData() or 0
        if height not in entry.sizes:
            if entry.state == "loading":
                self.size.setText("Checking size…")
                return  # asked again once the resolutions are known
            entry.sizes[height] = None
            anime = entry.anime

            def work():
                try:
                    size = self.site.episode_size(anime, first, height)
                except Exception:
                    size = 0
                self.events.size.emit(entry, height, size)

            threading.Thread(target=work, daemon=True).start()
        each = entry.sizes[height]
        if not each:
            self.size.setText("Checking size…" if each is None else "Size unknown")
            return
        count = sum(i.checkState(EP) == CHECKED and not i.isDisabled() for i in self.items())
        total = f"  ·  ≈ {size_name(each * count)} for {count}" if count > 1 else ""
        self.size.setText(f"≈ {size_name(each)} per episode{total}")

    def on_size(self, entry, height, size):
        entry.sizes[height] = size
        if entry is self.entry:
            self.show_size()
        if not size:
            del entry.sizes[height]  # asked again next time

    def on_anime(self, entry, anime):
        entry.anime = anime
        self.refresh(entry)
        if entry is self.entry:
            self.show_anime()
            self.fetch_poster(entry)

    def on_heights(self, entry, heights):
        entry.heights = heights
        self.refresh(entry)
        if entry is self.entry:
            self.set_qualities()

    def on_probed(self, entry, error):
        entry.error = error
        self.refresh(entry)
        if entry is self.entry:
            self.show_size()
            download = self.download()
            if self.screens.currentIndex() == DETAIL and not (download and download.running):
                self.say(error or "Ready")

    def on_poster(self, entry, data):
        entry.poster = data
        self.refresh(entry)
        if entry is self.entry:
            self.show_cover()

    # -- downloads ------------------------------------------------------------

    def toggle(self):
        download = self.download()
        if download and download.running:
            download.stop()
            return
        jobs = [(row, self.entry.anime.episodes[item.data(EP, INDEX)]) for row, item in enumerate(self.items())
                if item.checkState(EP) == CHECKED and not item.isDisabled()]
        if not jobs:
            self.say("Nothing checked")
            return
        height = self.quality.currentData() or 0
        self.settings.setValue("folder", self.folder.text())
        download = Download(self.site, self.slots, self.entry, jobs, height, Path(self.folder.text()))
        download.changed.connect(self.on_download)
        key = key_of(self.entry.result.url)
        self.downloads.pop(key, None)  # to the end: newest first
        self.downloads[key] = download
        for row in download.rows:
            self.show_row(download, row)
        download.worker.start()
        self.lock()
        self.say("Downloading in the background. You can go back and pick another anime.")

    def on_download(self, download, row):
        self.batches.refresh(download)
        if download is self.download():
            if row >= 0 and row < self.list.topLevelItemCount():
                self.list.blockSignals(True)
                self.show_row(download, row)
                self.list.blockSignals(False)
                if download.rows[row][1] == 0:  # an episode just started: keep it in view
                    self.list.scrollToItem(self.list.topLevelItem(row))
            if self.screens.currentIndex() == DETAIL:
                self.say(download.message)
        self.lock()
        if not download.running and row < 0:
            self.show_size()
            QApplication.alert(self)

    def show_downloads(self):
        self.batches.clear()
        for download in reversed(list(self.downloads.values())):
            self.batches.add(download)
        self.go_to(DOWNLOADS)
        self.say("Ready" if self.downloads else "Nothing downloading yet.")

    def clear_finished(self):
        self.downloads = {key: d for key, d in self.downloads.items() if d.running}
        self.show_downloads()

    # -- list actions --------------------------------------------------------

    def menu(self, pos):
        selected = self.list.selectedItems()
        menu = QMenu(self)
        menu.addAction("Check all", lambda: self.check(self.items(), CHECKED))
        menu.addAction("Uncheck all", lambda: self.check(self.items(), UNCHECKED))
        menu.addSeparator()
        menu.addAction("Check selected", lambda: self.check(selected, CHECKED)).setEnabled(bool(selected))
        menu.addAction("Uncheck selected", lambda: self.check(selected, UNCHECKED)).setEnabled(bool(selected))
        menu.addSeparator()
        menu.addAction("Open folder", self.open_folder)
        menu.exec(self.list.viewport().mapToGlobal(pos))

    def check(self, items, state):
        for item in items:
            if not item.isDisabled():
                item.setCheckState(EP, state)

    def play(self, item):
        if item.data(STATE, PATH):
            QDesktopServices.openUrl(QUrl.fromLocalFile(item.data(STATE, PATH)))

    def open_folder(self):
        folder = Path(self.folder.text())
        if self.entry.anime and (folder / clean_name(self.entry.anime.title)).is_dir():
            folder /= clean_name(self.entry.anime.title)
        QDesktopServices.openUrl(QUrl.fromLocalFile(str(folder)))

    def choose(self):
        path = QFileDialog.getExistingDirectory(self, "Save to", self.folder.text())
        if path:
            self.folder.setText(path)
            self.settings.setValue("folder", path)

    def closeEvent(self, event):
        running = self.running()
        if running:
            answer = QMessageBox.question(self, APP, "Stop downloading and exit?")
            if answer != QMessageBox.StandardButton.Yes:
                event.ignore()
                return
            for download in running:
                download.cancel.set()
            for download in running:
                download.worker.join(5)  # lets the downloader close its partial file
        self.settings.setValue("geometry", self.saveGeometry())
        event.accept()


def main():
    app = QApplication(sys.argv)
    app.setApplicationName(APP)
    app.setDesktopFileName("kotodl")  # ties the window to kotodl.desktop (icon on Wayland)
    classic(app)
    window = Window()
    window.show()
    return app.exec()
