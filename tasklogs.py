#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
TaskLogs - タスク時間計測フローティングウィジェットアプリ

PySide6 製の軽量デスクトップ常駐タイマー。
Google Apps Script (GAS) の Web アプリ URL へ計測データを POST 送信し、
オフライン時や送信エラー時はローカル (JSON / CSV) へ自動保存して次回まとめて再送します。
"""

from __future__ import annotations

import csv
import json
import os
import sys
import threading
import uuid
from datetime import datetime
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Tuple

import requests
from PySide6.QtCore import (
    QEasingCurve,
    QPoint,
    QPropertyAnimation,
    QRect,
    Qt,
    QTimer,
    Signal,
    QObject,
)
from PySide6.QtGui import QColor, QFont, QGuiApplication, QPainter, QPainterPath
from PySide6.QtWidgets import (
    QApplication,
    QDialog,
    QDialogButtonBox,
    QFormLayout,
    QFrame,
    QGridLayout,
    QHBoxLayout,
    QLabel,
    QLineEdit,
    QMessageBox,
    QPlainTextEdit,
    QPushButton,
    QSpinBox,
    QStackedWidget,
    QVBoxLayout,
    QWidget,
)

# ==============================================================================
# 定数・パス設定
# ==============================================================================
APP_NAME = "TaskLogs"
BASE_DIR = Path(__file__).resolve().parent
CONFIG_PATH = BASE_DIR / "config.json"
PENDING_QUEUE_PATH = BASE_DIR / "pending_queue.json"
HISTORY_CSV_PATH = BASE_DIR / "logs_history.csv"

CSV_HEADERS = [
    "client_id",
    "date",
    "user",
    "task",
    "memo",
    "start_time",
    "end_time",
    "duration_seconds",
    "duration_minutes",
    "saved_at",
]

DEFAULT_CONFIG: Dict[str, Any] = {
    "gas_url": "",
    "user_name": "担当者名",
    "tasks": [
        "営業・提案",
        "設計・図面",
        "積算・見積",
        "事務・手配",
        "現場・施工",
        "社内・会議",
        "その他",
    ],
    "collapse_delay_ms": 500,
    "position": None,
    "opacity": 0.96,
    "min_log_seconds": 1,
}

# サイズ定数
COMPACT_WIDTH = 160
COMPACT_HEIGHT = 38
EXPANDED_WIDTH = 304


# ==============================================================================
# ユーティリティ関数
# ==============================================================================
def load_json_safe(path: Path, default: Any) -> Any:
    if not path.exists():
        return default
    try:
        with path.open("r", encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return default


def save_json_atomic(path: Path, data: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = path.with_suffix(path.suffix + ".tmp")
    with tmp_path.open("w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, indent=2)
    os.replace(tmp_path, path)


def format_elapsed(seconds: int, always_hms: bool = False) -> str:
    seconds = max(0, int(seconds))
    h, rem = divmod(seconds, 3600)
    m, s = divmod(rem, 60)
    if always_hms or h > 0:
        return f"{h:02d}:{m:02d}:{s:02d}"
    return f"{m:02d}:{s:02d}"


def elide_text(text: str, max_chars: int = 7) -> str:
    if len(text) <= max_chars:
        return text
    return text[: max_chars - 1] + "…"


# ==============================================================================
# 設定管理
# ==============================================================================
def load_config() -> Dict[str, Any]:
    raw = load_json_safe(CONFIG_PATH, {})
    config = dict(DEFAULT_CONFIG)
    if isinstance(raw, dict):
        config.update(raw)

    tasks = config.get("tasks")
    if not isinstance(tasks, list) or not [str(t).strip() for t in tasks if str(t).strip()]:
        config["tasks"] = list(DEFAULT_CONFIG["tasks"])
    else:
        config["tasks"] = [str(t).strip() for t in tasks if str(t).strip()]

    try:
        config["collapse_delay_ms"] = max(100, min(5000, int(config.get("collapse_delay_ms", 500))))
    except Exception:
        config["collapse_delay_ms"] = 500

    try:
        config["min_log_seconds"] = max(0, int(config.get("min_log_seconds", 1)))
    except Exception:
        config["min_log_seconds"] = 1

    try:
        op = float(config.get("opacity", 0.96))
        config["opacity"] = max(0.5, min(1.0, op))
    except Exception:
        config["opacity"] = 0.96

    if not CONFIG_PATH.exists():
        save_json_atomic(CONFIG_PATH, config)
    return config


def save_config(config: Dict[str, Any]) -> None:
    save_json_atomic(CONFIG_PATH, config)


# ==============================================================================
# セッション・ローカル永続化管理（UI非依存）
# ==============================================================================
class TaskSessionManager:
    """タスク計測状態、CSV控え、未送信キューを管理するクラス。"""

    def __init__(
        self,
        config: Dict[str, Any],
        queue_path: Path = PENDING_QUEUE_PATH,
        history_path: Path = HISTORY_CSV_PATH,
    ) -> None:
        self.config = config
        self.queue_path = queue_path
        self.history_path = history_path
        self._lock = threading.Lock()

        self.current_task: Optional[str] = None
        self.current_start: Optional[datetime] = None
        self.current_memo: str = ""

        self._today_str = datetime.now().strftime("%Y/%m/%d")
        self._today_completed_seconds = self._load_today_seconds_from_csv(self._today_str)

    @property
    def is_running(self) -> bool:
        return self.current_task is not None and self.current_start is not None

    def _refresh_day_if_needed(self, now: datetime) -> None:
        today_str = now.strftime("%Y/%m/%d")
        if today_str != self._today_str:
            self._today_str = today_str
            self._today_completed_seconds = self._load_today_seconds_from_csv(today_str)

    def get_current_elapsed_seconds(self, now: Optional[datetime] = None) -> int:
        if not self.is_running or self.current_start is None:
            return 0
        now = now or datetime.now()
        return max(0, int((now - self.current_start).total_seconds()))

    def get_today_total_seconds(self, now: Optional[datetime] = None) -> int:
        now = now or datetime.now()
        self._refresh_day_if_needed(now)
        return self._today_completed_seconds + self.get_current_elapsed_seconds(now)

    def start_or_switch(self, task_name: str, memo: str = "") -> Optional[Dict[str, Any]]:
        """
        新しいタスクを開始する。すでに別タスクが計測中の場合は
        前のタスクを自動終了してローカル保存し、そのレコードを返す。
        同じタスクが既に計測中の場合はメモのみ更新して None を返す。
        """
        task_name = task_name.strip()
        if not task_name:
            return None

        now = datetime.now()
        self._refresh_day_if_needed(now)

        if self.current_task == task_name and self.current_start is not None:
            self.current_memo = memo.strip()
            return None

        finished_record = None
        if self.is_running:
            finished_record = self._finalize_current(now, memo_override=memo)

        self.current_task = task_name
        self.current_start = now
        self.current_memo = memo.strip()
        return finished_record

    def stop(self, memo: Optional[str] = None) -> Optional[Dict[str, Any]]:
        """現在のタスクを終了してローカル保存し、レコードを返す。"""
        if not self.is_running:
            return None
        now = datetime.now()
        self._refresh_day_if_needed(now)
        return self._finalize_current(now, memo_override=memo)

    def _finalize_current(
        self, end_dt: datetime, memo_override: Optional[str] = None
    ) -> Optional[Dict[str, Any]]:
        start_dt = self.current_start
        task_name = self.current_task
        final_memo = self.current_memo if memo_override is None else memo_override.strip()

        self.current_task = None
        self.current_start = None
        self.current_memo = ""

        if start_dt is None or task_name is None:
            return None

        duration_sec = max(0.0, (end_dt - start_dt).total_seconds())
        min_sec = int(self.config.get("min_log_seconds", 1))
        if duration_sec < min_sec:
            return None

        duration_min = round(duration_sec / 60.0, 2)
        record: Dict[str, Any] = {
            "client_id": uuid.uuid4().hex,
            "date": start_dt.strftime("%Y/%m/%d"),
            "user": str(self.config.get("user_name", "")).strip(),
            "task": task_name,
            "memo": final_memo,
            "start_time": start_dt.strftime("%H:%M:%S"),
            "end_time": end_dt.strftime("%H:%M:%S"),
            "duration_seconds": int(round(duration_sec)),
            "duration_minutes": duration_min,
            "saved_at": end_dt.strftime("%Y/%m/%d %H:%M:%S"),
        }

        if record["date"] == self._today_str:
            self._today_completed_seconds += record["duration_seconds"]

        self._append_history_csv(record)
        self._enqueue_pending(record)
        return record

    def _load_today_seconds_from_csv(self, today_str: str) -> int:
        if not self.history_path.exists():
            return 0
        total = 0
        try:
            with self.history_path.open("r", encoding="utf-8-sig", newline="") as f:
                reader = csv.DictReader(f)
                for row in reader:
                    if row.get("date") == today_str:
                        try:
                            total += int(float(row.get("duration_seconds", 0) or 0))
                        except ValueError:
                            pass
        except Exception:
            return 0
        return total

    def _append_history_csv(self, record: Dict[str, Any]) -> None:
        with self._lock:
            file_exists = self.history_path.exists() and self.history_path.stat().st_size > 0
            try:
                self.history_path.parent.mkdir(parents=True, exist_ok=True)
                with self.history_path.open("a", encoding="utf-8-sig", newline="") as f:
                    writer = csv.DictWriter(f, fieldnames=CSV_HEADERS)
                    if not file_exists:
                        writer.writeheader()
                    writer.writerow({k: record.get(k, "") for k in CSV_HEADERS})
            except Exception as e:
                print(f"[TaskLogs] CSVバックアップ書き込みエラー: {e}", file=sys.stderr)

    def _enqueue_pending(self, record: Dict[str, Any]) -> None:
        with self._lock:
            queue = self._read_pending_unlocked()
            queue.append(record)
            try:
                save_json_atomic(self.queue_path, queue)
            except Exception as e:
                print(f"[TaskLogs] 未送信キュー保存エラー: {e}", file=sys.stderr)

    def _read_pending_unlocked(self) -> List[Dict[str, Any]]:
        data = load_json_safe(self.queue_path, [])
        if isinstance(data, list):
            return [r for r in data if isinstance(r, dict)]
        return []

    def get_pending_records(self) -> List[Dict[str, Any]]:
        with self._lock:
            return list(self._read_pending_unlocked())

    def get_pending_count(self) -> int:
        with self._lock:
            return len(self._read_pending_unlocked())

    def remove_accepted_ids(self, accepted_ids: List[str]) -> int:
        if not accepted_ids:
            return self.get_pending_count()
        id_set = set(accepted_ids)
        with self._lock:
            queue = self._read_pending_unlocked()
            remaining = [r for r in queue if str(r.get("client_id", "")) not in id_set]
            try:
                save_json_atomic(self.queue_path, remaining)
            except Exception as e:
                print(f"[TaskLogs] 未送信キュー更新エラー: {e}", file=sys.stderr)
            return len(remaining)


# ==============================================================================
# GAS 送信クライアント
# ==============================================================================
class SyncSignals(QObject):
    sync_finished = Signal(bool, str, int)  # (ok, message, remaining_count)


class GasSyncClient:
    """未送信キューをまとめて GAS Web アプリへ POST 送信する。"""

    def __init__(self, session: TaskSessionManager) -> None:
        self.session = session
        self.signals = SyncSignals()
        self._send_lock = threading.Lock()
        self._is_syncing = False

    def sync_async(self, timeout: int = 12) -> None:
        if self._is_syncing:
            return
        thread = threading.Thread(target=self._run_sync, args=(timeout, True), daemon=True)
        thread.start()

    def sync_blocking(self, timeout: int = 5) -> Tuple[bool, str, int]:
        return self._run_sync(timeout, False)

    def _run_sync(self, timeout: int, emit_signal: bool) -> Tuple[bool, str, int]:
        if not self._send_lock.acquire(blocking=False):
            return False, "送信処理中", self.session.get_pending_count()

        self._is_syncing = True
        try:
            gas_url = str(self.session.config.get("gas_url", "")).strip()
            pending = self.session.get_pending_records()

            if not pending:
                result = (True, "未送信データなし", 0)
            elif not gas_url:
                result = (False, "GAS URL未設定（ローカル保存済み）", len(pending))
            else:
                result = self._post_records(gas_url, pending, timeout)
        finally:
            self._is_syncing = False
            self._send_lock.release()

        if emit_signal:
            self.signals.sync_finished.emit(*result)
        return result

    def _post_records(
        self, gas_url: str, records: List[Dict[str, Any]], timeout: int
    ) -> Tuple[bool, str, int]:
        payload = {"records": records}
        try:
            resp = requests.post(
                gas_url,
                json=payload,
                headers={"Content-Type": "application/json"},
                timeout=timeout,
                allow_redirects=True,
            )
            resp.raise_for_status()
            data = resp.json()
        except requests.exceptions.Timeout:
            return False, "送信タイムアウト（ローカル保持）", self.session.get_pending_count()
        except requests.exceptions.RequestException as e:
            return False, f"通信エラー: {e}", self.session.get_pending_count()
        except ValueError:
            return False, "GAS応答がJSON形式ではありません（デプロイ設定を確認）", self.session.get_pending_count()

        if data.get("status") != "ok":
            msg = data.get("message", "GAS側エラー")
            return False, f"送信失敗: {msg}", self.session.get_pending_count()

        accepted_ids = data.get("accepted_ids")
        if isinstance(accepted_ids, list) and accepted_ids:
            remaining = self.session.remove_accepted_ids([str(x) for x in accepted_ids])
        else:
            sent_ids = [str(r.get("client_id", "")) for r in records if r.get("client_id")]
            remaining = self.session.remove_accepted_ids(sent_ids)

        saved_count = int(data.get("saved_count", len(records)))
        return True, f"送信完了 ({saved_count}件)", remaining


# ==============================================================================
# 設定ダイアログ
# ==============================================================================
class SettingsDialog(QDialog):
    def __init__(self, config: Dict[str, Any], parent: Optional[QWidget] = None) -> None:
        super().__init__(parent)
        self.setWindowTitle("TaskLogs 設定")
        self.setModal(True)
        self.setMinimumWidth(460)
        self.setWindowFlags(self.windowFlags() | Qt.WindowStaysOnTopHint)

        self._config = dict(config)
        self._build_ui()
        self._apply_styles()

    def _build_ui(self) -> None:
        layout = QVBoxLayout(self)
        layout.setContentsMargins(18, 16, 18, 16)
        layout.setSpacing(12)

        form = QFormLayout()
        form.setSpacing(10)
        form.setLabelAlignment(Qt.AlignRight | Qt.AlignVCenter)

        # GAS URL
        url_row = QHBoxLayout()
        url_row.setSpacing(6)
        self.url_edit = QLineEdit(str(self._config.get("gas_url", "")))
        self.url_edit.setPlaceholderText("https://script.google.com/macros/s/.../exec")
        self.test_btn = QPushButton("接続テスト")
        self.test_btn.clicked.connect(self._test_connection)
        url_row.addWidget(self.url_edit, 1)
        url_row.addWidget(self.test_btn)
        form.addRow("GAS WebアプリURL:", url_row)

        # 担当者名
        self.user_edit = QLineEdit(str(self._config.get("user_name", "")))
        self.user_edit.setPlaceholderText("例: 山田 太郎")
        form.addRow("担当者名:", self.user_edit)

        # 折りたたみ遅延
        self.delay_spin = QSpinBox()
        self.delay_spin.setRange(100, 5000)
        self.delay_spin.setSingleStep(100)
        self.delay_spin.setSuffix(" ms")
        self.delay_spin.setValue(int(self._config.get("collapse_delay_ms", 500)))
        form.addRow("自動格納までの時間:", self.delay_spin)

        # タスク一覧
        self.tasks_edit = QPlainTextEdit()
        self.tasks_edit.setPlaceholderText("1行に1タスクずつ入力してください")
        self.tasks_edit.setPlainText("\n".join(self._config.get("tasks", [])))
        self.tasks_edit.setMinimumHeight(140)
        form.addRow("タスク区分一覧\n(1行1項目):", self.tasks_edit)

        layout.addLayout(form)

        self.status_label = QLabel("")
        self.status_label.setWordWrap(True)
        self.status_label.setObjectName("statusHint")
        layout.addWidget(self.status_label)

        buttons = QDialogButtonBox(QDialogButtonBox.Save | QDialogButtonBox.Cancel)
        buttons.button(QDialogButtonBox.Save).setText("保存")
        buttons.button(QDialogButtonBox.Cancel).setText("キャンセル")
        buttons.accepted.connect(self._on_save)
        buttons.rejected.connect(self.reject)
        layout.addWidget(buttons)

    def _apply_styles(self) -> None:
        self.setStyleSheet(
            """
            QDialog {
                background-color: #1E242E;
                color: #F3F4F6;
            }
            QLabel {
                color: #D1D5DB;
                font-size: 12px;
            }
            QLabel#statusHint {
                color: #93C5FD;
                font-size: 11px;
            }
            QLineEdit, QPlainTextEdit, QSpinBox {
                background-color: #111827;
                color: #F9FAFB;
                border: 1px solid #374151;
                border-radius: 6px;
                padding: 6px 8px;
                font-size: 12px;
            }
            QLineEdit:focus, QPlainTextEdit:focus, QSpinBox:focus {
                border: 1px solid #10B981;
            }
            QPushButton {
                background-color: #374151;
                color: #F9FAFB;
                border: none;
                border-radius: 6px;
                padding: 6px 12px;
                font-size: 12px;
            }
            QPushButton:hover {
                background-color: #4B5563;
            }
            """
        )

    def _test_connection(self) -> None:
        url = self.url_edit.text().strip()
        if not url:
            self.status_label.setStyleSheet("color: #FCA5A5;")
            self.status_label.setText("URLを入力してからテストしてください。")
            return

        self.test_btn.setEnabled(False)
        self.status_label.setStyleSheet("color: #93C5FD;")
        self.status_label.setText("接続確認中...")
        QApplication.processEvents()

        try:
            resp = requests.get(url, timeout=8, allow_redirects=True)
            resp.raise_for_status()
            data = resp.json()
            if data.get("status") == "ok":
                self.status_label.setStyleSheet("color: #6EE7B7;")
                self.status_label.setText("接続成功: GAS Webアプリは正常に応答しています。")
            else:
                self.status_label.setStyleSheet("color: #FCD34D;")
                self.status_label.setText(f"応答を受け取りましたが想定外の内容です: {data}")
        except Exception as e:
            self.status_label.setStyleSheet("color: #FCA5A5;")
            self.status_label.setText(f"接続エラー: {e}")
        finally:
            self.test_btn.setEnabled(True)

    def _on_save(self) -> None:
        raw_lines = self.tasks_edit.toPlainText().splitlines()
        tasks = [line.strip() for line in raw_lines if line.strip()]
        if not tasks:
            QMessageBox.warning(self, "入力エラー", "タスク区分を1つ以上入力してください。")
            return

        self._config["gas_url"] = self.url_edit.text().strip()
        self._config["user_name"] = self.user_edit.text().strip()
        self._config["tasks"] = tasks
        self._config["collapse_delay_ms"] = int(self.delay_spin.value())
        self.accept()

    def get_updated_config(self) -> Dict[str, Any]:
        return self._config


# ==============================================================================
# メイン フローティングウィジェット
# ==============================================================================
class TaskLogsWidget(QWidget):
    def __init__(self) -> None:
        super().__init__()
        self.config = load_config()
        self.session = TaskSessionManager(self.config)
        self.sync_client = GasSyncClient(self.session)
        self.sync_client.signals.sync_finished.connect(self._on_sync_finished)

        self._expanded = False
        self._dialog_open = False
        self._dragging = False
        self._drag_offset = QPoint()
        self._compact_anchor_rect: Optional[QRect] = None
        self._last_sync_message = ""

        self.task_buttons: Dict[str, QPushButton] = {}

        # タイマー設定
        self.collapse_timer = QTimer(self)
        self.collapse_timer.setSingleShot(True)
        self.collapse_timer.timeout.connect(self._try_collapse)

        self.tick_timer = QTimer(self)
        self.tick_timer.setInterval(1000)
        self.tick_timer.timeout.connect(self._update_time_labels)
        self.tick_timer.start()

        # アニメーション
        self.anim = QPropertyAnimation(self, b"geometry", self)
        self.anim.setDuration(190)
        self.anim.setEasingCurve(QEasingCurve.OutCubic)
        self.anim.finished.connect(self._on_animation_finished)

        self._setup_window()
        self._build_ui()
        self._apply_styles()
        self._restore_position()
        self._update_ui_state()

        # 起動時に未送信キューがあればバックグラウンド再送を試行
        if self.session.get_pending_count() > 0 and self.config.get("gas_url"):
            QTimer.singleShot(1500, self.sync_client.sync_async)

    def _setup_window(self) -> None:
        flags = Qt.FramelessWindowHint | Qt.WindowStaysOnTopHint
        if sys.platform.startswith("win"):
            flags |= Qt.Tool
        self.setWindowFlags(flags)
        self.setAttribute(Qt.WA_TranslucentBackground, True)
        self.setWindowOpacity(float(self.config.get("opacity", 0.96)))
        self.setWindowTitle(APP_NAME)
        self.setMouseTracking(True)

    def _build_ui(self) -> None:
        root_layout = QVBoxLayout(self)
        root_layout.setContentsMargins(0, 0, 0, 0)
        root_layout.setSpacing(0)

        self.stack = QStackedWidget(self)
        root_layout.addWidget(self.stack)

        # --- 通常時（コンパクトカプセル） ---
        self.compact_page = QWidget()
        compact_layout = QHBoxLayout(self.compact_page)
        compact_layout.setContentsMargins(12, 0, 12, 0)
        compact_layout.setSpacing(7)

        self.status_dot = QLabel()
        self.status_dot.setFixedSize(9, 9)
        self.status_dot.setObjectName("dotIdle")

        self.compact_task_label = QLabel("計測停止中")
        self.compact_task_label.setObjectName("compactIdle")

        self.compact_time_label = QLabel("")
        self.compact_time_label.setObjectName("compactTime")
        self.compact_time_label.setAlignment(Qt.AlignRight | Qt.AlignVCenter)

        compact_layout.addWidget(self.status_dot)
        compact_layout.addWidget(self.compact_task_label, 1)
        compact_layout.addWidget(self.compact_time_label)

        # --- ホバー時（展開カード） ---
        self.expanded_page = QWidget()
        self.exp_layout = QVBoxLayout(self.expanded_page)
        self.exp_layout.setContentsMargins(12, 10, 12, 10)
        self.exp_layout.setSpacing(8)

        # ヘッダー行
        header_row = QHBoxLayout()
        header_row.setSpacing(6)

        self.exp_dot = QLabel()
        self.exp_dot.setFixedSize(8, 8)
        self.exp_dot.setObjectName("dotIdle")

        self.exp_title_label = QLabel("TaskLogs")
        self.exp_title_label.setObjectName("headerTitle")

        self.exp_timer_label = QLabel("待機中")
        self.exp_timer_label.setObjectName("headerTimer")

        self.settings_btn = QPushButton("⚙")
        self.settings_btn.setObjectName("iconBtn")
        self.settings_btn.setToolTip("設定（GAS URL・タスク・担当者）")
        self.settings_btn.setFixedSize(24, 24)
        self.settings_btn.clicked.connect(self._open_settings)

        self.close_btn = QPushButton("×")
        self.close_btn.setObjectName("closeBtn")
        self.close_btn.setToolTip("アプリ終了（計測中は自動送信）")
        self.close_btn.setFixedSize(24, 24)
        self.close_btn.clicked.connect(self.close)

        header_row.addWidget(self.exp_dot)
        header_row.addWidget(self.exp_title_label)
        header_row.addWidget(self.exp_timer_label, 1)
        header_row.addWidget(self.settings_btn)
        header_row.addWidget(self.close_btn)
        self.exp_layout.addLayout(header_row)

        # 区切り線
        line = QFrame()
        line.setFrameShape(QFrame.HLine)
        line.setObjectName("divider")
        self.exp_layout.addWidget(line)

        # タスクボタン 2列グリッド
        self.task_grid = QGridLayout()
        self.task_grid.setSpacing(6)
        self.exp_layout.addLayout(self.task_grid)
        self._rebuild_task_buttons()

        # 案件名・メモ 入力欄
        self.memo_edit = QLineEdit()
        self.memo_edit.setPlaceholderText("案件名／メモ（任意）")
        self.memo_edit.setClearButtonEnabled(True)
        self.memo_edit.setObjectName("memoInput")
        self.memo_edit.returnPressed.connect(self.memo_edit.clearFocus)
        self.exp_layout.addWidget(self.memo_edit)

        # 停止（休憩）ボタン
        self.stop_btn = QPushButton("■  停止（休憩）")
        self.stop_btn.setObjectName("stopBtn")
        self.stop_btn.setMinimumHeight(30)
        self.stop_btn.clicked.connect(self._on_stop_clicked)
        self.exp_layout.addWidget(self.stop_btn)

        # フッター（本日合計 & 未送信バッジ）
        footer_row = QHBoxLayout()
        footer_row.setSpacing(6)

        self.today_label = QLabel("本日合計: 00:00:00")
        self.today_label.setObjectName("footerText")

        self.sync_btn = QPushButton("")
        self.sync_btn.setObjectName("syncBadge")
        self.sync_btn.setVisible(False)
        self.sync_btn.setToolTip("クリックして未送信データを再送")
        self.sync_btn.clicked.connect(self._on_manual_sync)

        footer_row.addWidget(self.today_label, 1)
        footer_row.addWidget(self.sync_btn)
        self.exp_layout.addLayout(footer_row)

        self.stack.addWidget(self.compact_page)
        self.stack.addWidget(self.expanded_page)
        self.stack.setCurrentWidget(self.compact_page)

    def _rebuild_task_buttons(self) -> None:
        while self.task_grid.count():
            item = self.task_grid.takeAt(0)
            widget = item.widget()
            if widget is not None:
                widget.deleteLater()
        self.task_buttons.clear()

        tasks = self.config.get("tasks", DEFAULT_CONFIG["tasks"])
        for idx, task_name in enumerate(tasks):
            btn = QPushButton(task_name)
            btn.setObjectName("taskBtn")
            btn.setMinimumHeight(30)
            btn.setCursor(Qt.PointingHandCursor)
            btn.clicked.connect(lambda checked=False, name=task_name: self._on_task_clicked(name))
            row, col = divmod(idx, 2)
            # 最後のタスクが奇数個で単独行の場合は横2列に広げる
            if idx == len(tasks) - 1 and len(tasks) % 2 == 1:
                self.task_grid.addWidget(btn, row, 0, 1, 2)
            else:
                self.task_grid.addWidget(btn, row, col)
            self.task_buttons[task_name] = btn

    def _apply_styles(self) -> None:
        self.setStyleSheet(
            """
            QLabel {
                color: #F3F4F6;
                background: transparent;
            }
            QLabel#dotIdle {
                background-color: #6B7280;
                border-radius: 4px;
            }
            QLabel#dotActive {
                background-color: #10B981;
                border-radius: 4px;
            }
            QLabel#compactIdle {
                color: #9CA3AF;
                font-size: 12px;
                font-weight: 500;
            }
            QLabel#compactActive {
                color: #F9FAFB;
                font-size: 12px;
                font-weight: 600;
            }
            QLabel#compactTime {
                color: #6EE7B7;
                font-size: 12px;
                font-weight: 700;
                font-family: "Menlo", "Consolas", "SF Mono", monospace;
            }
            QLabel#headerTitle {
                color: #F9FAFB;
                font-size: 12px;
                font-weight: 700;
            }
            QLabel#headerTimer {
                color: #9CA3AF;
                font-size: 11px;
                font-weight: 600;
                font-family: "Menlo", "Consolas", "SF Mono", monospace;
            }
            QLabel#headerTimerActive {
                color: #6EE7B7;
                font-size: 11px;
                font-weight: 700;
                font-family: "Menlo", "Consolas", "SF Mono", monospace;
            }
            QFrame#divider {
                color: #374151;
                background-color: #374151;
                max-height: 1px;
                border: none;
            }
            QPushButton#taskBtn {
                background-color: #2B3342;
                color: #E5E7EB;
                border: 1px solid #3B4454;
                border-radius: 7px;
                padding: 4px 8px;
                font-size: 12px;
                font-weight: 500;
            }
            QPushButton#taskBtn:hover {
                background-color: #384357;
                border-color: #60A5FA;
            }
            QPushButton#taskBtnActive {
                background-color: #065F46;
                color: #ECFDF5;
                border: 1px solid #10B981;
                border-radius: 7px;
                padding: 4px 8px;
                font-size: 12px;
                font-weight: 700;
            }
            QLineEdit#memoInput {
                background-color: #111827;
                color: #F9FAFB;
                border: 1px solid #374151;
                border-radius: 6px;
                padding: 5px 8px;
                font-size: 12px;
            }
            QLineEdit#memoInput:focus {
                border: 1px solid #10B981;
            }
            QPushButton#stopBtn {
                background-color: #374151;
                color: #E5E7EB;
                border: 1px solid #4B5563;
                border-radius: 7px;
                font-size: 12px;
                font-weight: 600;
            }
            QPushButton#stopBtn:hover:enabled {
                background-color: #7F1D1D;
                border-color: #EF4444;
                color: #FEF2F2;
            }
            QPushButton#stopBtn:disabled {
                color: #6B7280;
                background-color: #1F2937;
                border-color: #2D3748;
            }
            QPushButton#iconBtn {
                background-color: transparent;
                color: #9CA3AF;
                border: none;
                border-radius: 5px;
                font-size: 13px;
            }
            QPushButton#iconBtn:hover {
                background-color: #374151;
                color: #F9FAFB;
            }
            QPushButton#closeBtn {
                background-color: transparent;
                color: #9CA3AF;
                border: none;
                border-radius: 5px;
                font-size: 15px;
                font-weight: 700;
            }
            QPushButton#closeBtn:hover {
                background-color: #DC2626;
                color: #FFFFFF;
            }
            QLabel#footerText {
                color: #9CA3AF;
                font-size: 11px;
            }
            QPushButton#syncBadge {
                background-color: #78350F;
                color: #FDE68A;
                border: 1px solid #D97706;
                border-radius: 8px;
                padding: 2px 7px;
                font-size: 10px;
                font-weight: 600;
            }
            QPushButton#syncBadge:hover {
                background-color: #92400E;
            }
            """
        )

    # ------------------------------------------------------------------
    # 描画（角丸グラス調背景）
    # ------------------------------------------------------------------
    def paintEvent(self, event) -> None:
        painter = QPainter(self)
        painter.setRenderHint(QPainter.Antialiasing)

        radius = 19.0 if not self._expanded else 14.0
        rect = self.rect().adjusted(1, 1, -1, -1)

        path = QPainterPath()
        path.addRoundedRect(rect.x(), rect.y(), rect.width(), rect.height(), radius, radius)

        bg_color = QColor(20, 26, 36, 240)
        border_color = QColor(16, 185, 129, 185) if self.session.is_running else QColor(75, 85, 99, 180)

        painter.fillPath(path, bg_color)
        painter.setPen(border_color)
        painter.drawPath(path)

    # ------------------------------------------------------------------
    # 位置計算・アニメーション
    # ------------------------------------------------------------------
    def _current_screen_rect(self, point: Optional[QPoint] = None) -> QRect:
        screen = None
        if point is not None:
            screen = QGuiApplication.screenAt(point)
        if screen is None:
            screen = self.screen() or QGuiApplication.primaryScreen()
        return screen.availableGeometry()

    def _clamp_rect(self, rect: QRect) -> QRect:
        avail = self._current_screen_rect(rect.center())
        x = max(avail.left() + 8, min(rect.left(), avail.right() - rect.width() - 8))
        y = max(avail.top() + 8, min(rect.top(), avail.bottom() - rect.height() - 8))
        return QRect(x, y, rect.width(), rect.height())

    def _calc_expanded_size(self) -> Tuple[int, int]:
        self.expanded_page.ensurePolished()
        self.exp_layout.activate()
        hint_h = self.expanded_page.sizeHint().height()
        return EXPANDED_WIDTH, max(200, hint_h)

    def _restore_position(self) -> None:
        pos = self.config.get("position")
        if isinstance(pos, dict) and "x" in pos and "y" in pos:
            rect = QRect(int(pos["x"]), int(pos["y"]), COMPACT_WIDTH, COMPACT_HEIGHT)
        else:
            avail = self._current_screen_rect()
            rect = QRect(
                avail.right() - COMPACT_WIDTH - 24,
                avail.bottom() - COMPACT_HEIGHT - 28,
                COMPACT_WIDTH,
                COMPACT_HEIGHT,
            )
        rect = self._clamp_rect(rect)
        self.setGeometry(rect)
        self._compact_anchor_rect = rect

    def _save_position(self) -> None:
        base_rect = self._compact_anchor_rect or self.geometry()
        self.config["position"] = {"x": base_rect.x(), "y": base_rect.y()}
        save_config(self.config)

    def _expand_widget(self) -> None:
        self.collapse_timer.stop()
        if self._expanded:
            return
        self._expanded = True
        self._compact_anchor_rect = QRect(self.geometry())

        exp_w, exp_h = self._calc_expanded_size()
        avail = self._current_screen_rect(self._compact_anchor_rect.center())

        # 右半分にあるなら右端合わせ、左半分なら左端合わせ
        if self._compact_anchor_rect.center().x() > avail.center().x():
            target_x = self._compact_anchor_rect.right() - exp_w + 1
        else:
            target_x = self._compact_anchor_rect.left()

        # 下半分にあるなら下端合わせ、上半分なら上端合わせ
        if self._compact_anchor_rect.center().y() > avail.center().y():
            target_y = self._compact_anchor_rect.bottom() - exp_h + 1
        else:
            target_y = self._compact_anchor_rect.top()

        target_rect = self._clamp_rect(QRect(target_x, target_y, exp_w, exp_h))

        self.stack.setCurrentWidget(self.expanded_page)
        self.anim.stop()
        self.anim.setStartValue(self.geometry())
        self.anim.setEndValue(target_rect)
        self.anim.start()
        self.update()

    def _try_collapse(self) -> None:
        if not self._expanded:
            return
        if self._dialog_open or self._dragging or self.memo_edit.hasFocus():
            return
        if self.underMouse():
            return

        self._expanded = False
        anchor = self._compact_anchor_rect or QRect(
            self.geometry().right() - COMPACT_WIDTH + 1,
            self.geometry().bottom() - COMPACT_HEIGHT + 1,
            COMPACT_WIDTH,
            COMPACT_HEIGHT,
        )
        target_rect = self._clamp_rect(QRect(anchor.x(), anchor.y(), COMPACT_WIDTH, COMPACT_HEIGHT))

        self.anim.stop()
        self.anim.setStartValue(self.geometry())
        self.anim.setEndValue(target_rect)
        self.anim.start()
        self.update()

    def _on_animation_finished(self) -> None:
        if not self._expanded:
            self.stack.setCurrentWidget(self.compact_page)
            self.update()

    # ------------------------------------------------------------------
    # マウスイベント（ホバー & ドラッグ移動）
    # ------------------------------------------------------------------
    def enterEvent(self, event) -> None:
        self.collapse_timer.stop()
        if not self._expanded:
            self._expand_widget()
        super().enterEvent(event)

    def leaveEvent(self, event) -> None:
        if self._expanded and not self._dialog_open and not self._dragging:
            delay = int(self.config.get("collapse_delay_ms", 500))
            self.collapse_timer.start(delay)
        super().leaveEvent(event)

    def mousePressEvent(self, event) -> None:
        if event.button() == Qt.LeftButton:
            self._dragging = True
            self._drag_offset = event.globalPosition().toPoint() - self.frameGeometry().topLeft()
            self.collapse_timer.stop()
            event.accept()
            return
        super().mousePressEvent(event)

    def mouseMoveEvent(self, event) -> None:
        if self._dragging and event.buttons() & Qt.LeftButton:
            new_pos = event.globalPosition().toPoint() - self._drag_offset
            clamped = self._clamp_rect(QRect(new_pos, self.size()))
            self.move(clamped.topLeft())
            event.accept()
            return
        super().mouseMoveEvent(event)

    def mouseReleaseEvent(self, event) -> None:
        if event.button() == Qt.LeftButton and self._dragging:
            self._dragging = False
            cur = self.geometry()
            if not self._expanded:
                self._compact_anchor_rect = QRect(cur)
            else:
                avail = self._current_screen_rect(cur.center())
                ax = cur.right() - COMPACT_WIDTH + 1 if cur.center().x() > avail.center().x() else cur.left()
                ay = cur.bottom() - COMPACT_HEIGHT + 1 if cur.center().y() > avail.center().y() else cur.top()
                self._compact_anchor_rect = self._clamp_rect(QRect(ax, ay, COMPACT_WIDTH, COMPACT_HEIGHT))
            self._save_position()
            if not self.underMouse() and self._expanded:
                self.collapse_timer.start(int(self.config.get("collapse_delay_ms", 500)))
            event.accept()
            return
        super().mouseReleaseEvent(event)

    # ------------------------------------------------------------------
    # タスク操作・UI更新
    # ------------------------------------------------------------------
    def _on_task_clicked(self, task_name: str) -> None:
        memo = self.memo_edit.text().strip()
        finished = self.session.start_or_switch(task_name, memo=memo)
        self._update_ui_state()
        if finished is not None:
            self.sync_client.sync_async()

    def _on_stop_clicked(self) -> None:
        memo = self.memo_edit.text().strip()
        finished = self.session.stop(memo=memo)
        self._update_ui_state()
        if finished is not None:
            self.sync_client.sync_async()

    def _on_manual_sync(self) -> None:
        self.sync_btn.setText("送信中…")
        self.sync_btn.setEnabled(False)
        self.sync_client.sync_async()

    def _on_sync_finished(self, ok: bool, message: str, remaining: int) -> None:
        self._last_sync_message = message
        self.sync_btn.setEnabled(True)
        self._update_sync_badge(remaining)
        if not ok:
            self.sync_btn.setToolTip(f"{message}\nクリックで再送")

    def _update_sync_badge(self, remaining: Optional[int] = None) -> None:
        if remaining is None:
            remaining = self.session.get_pending_count()
        if remaining > 0:
            self.sync_btn.setText(f"未送信 {remaining}件")
            self.sync_btn.setVisible(True)
            if not self.config.get("gas_url"):
                self.sync_btn.setToolTip("GAS URLが未設定です（ローカル保存済み）")
            else:
                tip = self._last_sync_message or "オフラインまたは送信エラー"
                self.sync_btn.setToolTip(f"{tip}\nクリックで再送")
        else:
            self.sync_btn.setVisible(False)

    def _update_ui_state(self) -> None:
        running = self.session.is_running
        current_task = self.session.current_task or ""

        # ステータスドット
        dot_name = "dotActive" if running else "dotIdle"
        for dot in (self.status_dot, self.exp_dot):
            dot.setObjectName(dot_name)
            dot.style().unpolish(dot)
            dot.style().polish(dot)

        # コンパクト表示
        if running:
            self.compact_task_label.setText(elide_text(current_task, 6))
            self.compact_task_label.setObjectName("compactActive")
            self.exp_timer_label.setObjectName("headerTimerActive")
        else:
            self.compact_task_label.setText("計測停止中")
            self.compact_task_label.setObjectName("compactIdle")
            self.compact_time_label.setText("")
            self.exp_timer_label.setText("待機中")
            self.exp_timer_label.setObjectName("headerTimer")

        for lbl in (self.compact_task_label, self.exp_timer_label):
            lbl.style().unpolish(lbl)
            lbl.style().polish(lbl)

        # タスクボタンのハイライト
        for name, btn in self.task_buttons.items():
            btn.setObjectName("taskBtnActive" if (running and name == current_task) else "taskBtn")
            btn.style().unpolish(btn)
            btn.style().polish(btn)

        # 停止ボタン
        self.stop_btn.setEnabled(running)

        self._update_time_labels()
        self._update_sync_badge()
        self.update()

    def _update_time_labels(self) -> None:
        now = datetime.now()
        if self.session.is_running:
            elapsed = self.session.get_current_elapsed_seconds(now)
            elapsed_text = format_elapsed(elapsed, always_hms=False)
            self.compact_time_label.setText(elapsed_text)
            self.exp_timer_label.setText(f"{elide_text(self.session.current_task or '', 7)} {elapsed_text}")

        total_today = self.session.get_today_total_seconds(now)
        self.today_label.setText(f"本日合計: {format_elapsed(total_today, always_hms=True)}")

    # ------------------------------------------------------------------
    # 設定・終了処理
    # ------------------------------------------------------------------
    def _open_settings(self) -> None:
        self._dialog_open = True
        self.collapse_timer.stop()
        try:
            dlg = SettingsDialog(self.config, parent=self)
            if dlg.exec() == QDialog.Accepted:
                self.config = dlg.get_updated_config()
                save_config(self.config)
                self.session.config = self.config
                self._rebuild_task_buttons()
                self._update_ui_state()

                # 展開中なら高さの変化に合わせてサイズを再調整
                if self._expanded:
                    exp_w, exp_h = self._calc_expanded_size()
                    cur = self.geometry()
                    target = self._clamp_rect(QRect(cur.x(), cur.y(), exp_w, exp_h))
                    self.setGeometry(target)

                # URL設定後、未送信分があれば即再送
                if self.session.get_pending_count() > 0 and self.config.get("gas_url"):
                    self.sync_client.sync_async()
        finally:
            self._dialog_open = False
            if not self.underMouse() and self._expanded:
                self.collapse_timer.start(int(self.config.get("collapse_delay_ms", 500)))

    def closeEvent(self, event) -> None:
        self._save_position()
        if self.session.is_running:
            memo = self.memo_edit.text().strip()
            self.session.stop(memo=memo)
        # 終了時は短いタイムアウトで未送信分を同期送信試行（失敗してもキューに残る）
        if self.session.get_pending_count() > 0 and self.config.get("gas_url"):
            self.sync_client.sync_blocking(timeout=5)
        super().closeEvent(event)


def main() -> int:
    app = QApplication(sys.argv)
    app.setApplicationName(APP_NAME)
    app.setQuitOnLastWindowClosed(True)

    # OSに合わせた見やすいフォントを指定
    font = QFont()
    if sys.platform == "darwin":
        font.setFamily("Hiragino Sans")
    elif sys.platform.startswith("win"):
        font.setFamily("Yu Gothic UI")
    font.setPointSize(10)
    app.setFont(font)

    widget = TaskLogsWidget()
    widget.show()
    return app.exec()


if __name__ == "__main__":
    sys.exit(main())
