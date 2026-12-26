/**
 * TaskLogs - Google Apps Script (GAS) バックエンド
 *
 * 機能:
 * 1. doPost(e): デスクトップアプリから送信されたJSONデータを受信し、「ログ」シートへ追記
 * 2. doGet(e):  接続テスト用エンドポイント
 * 3. setupSheets(): 「ログ」「日次集計」シートを自動生成・書式設定（初回・手動実行）
 * 4. onOpen(): スプレッドシート上部に「TaskLogs」メニューを追加
 */

const SHEET_LOG = 'ログ';
const SHEET_SUMMARY = '日次集計';
const PROP_TASKS = 'tasklogs_tasks_json';
const PROP_TASKS_UPDATED_AT = 'tasklogs_tasks_updated_at';
// スタンドアロンApps Scriptを使う場合のみ、対象スプレッドシートのIDを入力してください（シートに紐付いている場合は空欄のままでOK）
const SPREADSHEET_ID = '';
const GAS_CODE_VERSION = '2026-12-26-v2';

const LOG_HEADERS = [
  '日付',
  '担当者',
  'タスク区分',
  '案件名・メモ',
  '開始時刻',
  '終了時刻',
  '作業時間（分）',
  '送信日時',
];

const DEFAULT_TASKS = [
  'よろず朝会',
  'デスクワーク',
  '電話対応',
  'メール対応',
  '相談対応',
  'ミーティング',
  'その他',
];

/**
 * スプレッドシートを開いた時にカスタムメニューを追加
 */
function onOpen() {
  SpreadsheetApp.getUi()
    .createMenu('TaskLogs')
    .addItem('初期セットアップ（シート作成・集計式生成）', 'setupSheets')
    .addItem('日次集計シートを再生成（数式リセット）', 'buildDailySummarySheet')
    .addToUi();
}

/**
 * 接続テスト・共通設定取得用 GET ハンドラ
 */
function doGet() {
  let spreadsheetUrl = '';
  let spreadsheetError = '';
  try {
    const ss = getTargetSpreadsheet();
    if (ss) spreadsheetUrl = ss.getUrl();
  } catch (err) {
    spreadsheetError = String(err && err.message ? err.message : err);
  }
  const hasConstId = Boolean(String(SPREADSHEET_ID || '').trim());
  const hasPropId = Boolean(String(PropertiesService.getScriptProperties().getProperty('SPREADSHEET_ID') || '').trim());
  const shared = getSharedTasks();
  return createJsonResponse({
    status: 'ok',
    message: 'TaskLogs GAS endpoint is active.',
    version: GAS_CODE_VERSION,
    spreadsheet_id_set: hasConstId || hasPropId,
    spreadsheet_url: spreadsheetUrl,
    spreadsheet_error: spreadsheetError,
    tasks: shared.tasks,
    tasks_updated_at: shared.tasks_updated_at,
    timestamp: formatDateTime(new Date()),
  });
}

/**
 * タスクログ受信 POST ハンドラ
 * 単一オブジェクト / 配列 / { records: [...] } のいずれのJSON形式にも対応
 */
function doPost(e) {
  const lock = LockService.getScriptLock();
  try {
    // 同時書き込みの競合を防ぐ（最大15秒待機）
    lock.waitLock(15000);

    if (!e || !e.postData || !e.postData.contents) {
      return createJsonResponse({
        status: 'error',
        message: 'Empty request body.',
      });
    }

    const payload = JSON.parse(e.postData.contents);

    // 項目一覧の同期更新（Mac / Web 共通）
    if (payload && !Array.isArray(payload) && payload.action === 'update_tasks') {
      const saved = saveSharedTasks(payload.tasks, payload.tasks_updated_at);
      let spreadsheetUrl = '';
      try {
        const activeSs = getTargetSpreadsheet();
        if (activeSs) spreadsheetUrl = activeSs.getUrl();
      } catch (_) {
        // ignore
      }
      return createJsonResponse({
        status: 'ok',
        tasks: saved.tasks,
        tasks_updated_at: saved.tasks_updated_at,
        spreadsheet_url: spreadsheetUrl,
        timestamp: formatDateTime(new Date()),
      });
    }

    const records = normalizeRecords(payload);

    if (records.length === 0) {
      const sharedEmpty = getSharedTasks();
      return createJsonResponse({
        status: 'ok',
        saved_count: 0,
        accepted_ids: [],
        tasks: sharedEmpty.tasks,
        tasks_updated_at: sharedEmpty.tasks_updated_at,
        message: 'No records to process.',
      });
    }

    const ss = getTargetSpreadsheet();
    if (!ss) {
      return createJsonResponse({
        status: 'error',
        message: 'スプレッドシートが見つかりません。シートの「拡張機能 → Apps Script」からデプロイするか、Code.gs 上部の SPREADSHEET_ID を設定してください。',
      });
    }
    const logSheet = ensureLogSheet(ss);
    const cache = CacheService.getScriptCache();

    const nowText = formatDateTime(new Date());
    const rowsToAppend = [];
    const acceptedIds = [];
    const duplicateIds = [];

    for (let i = 0; i < records.length; i++) {
      const rec = records[i];
      const clientId = rec.client_id ? String(rec.client_id).trim() : '';

      // 短時間以内の同一client_id再送による二重登録を防止（6時間保持）
      if (clientId) {
        const cacheKey = 'tasklogs_cid_' + clientId;
        if (cache.get(cacheKey)) {
          acceptedIds.push(clientId);
          duplicateIds.push(clientId);
          continue;
        }
      }

      const row = buildLogRow(rec, nowText);
      rowsToAppend.push({ row: row, clientId: clientId });
    }

    if (rowsToAppend.length > 0) {
      const startRow = logSheet.getLastRow() + 1;
      const values = rowsToAppend.map(function (item) {
        return item.row;
      });
      logSheet.getRange(startRow, 1, values.length, LOG_HEADERS.length).setValues(values);

      // 数値・日付の表示書式を設定
      logSheet.getRange(startRow, 1, values.length, 1).setNumberFormat('yyyy/mm/dd');
      logSheet.getRange(startRow, 5, values.length, 2).setNumberFormat('hh:mm:ss');
      logSheet.getRange(startRow, 7, values.length, 1).setNumberFormat('0.00');
      logSheet.getRange(startRow, 8, values.length, 1).setNumberFormat('yyyy/mm/dd hh:mm:ss');

      // キャッシュに保存済みIDを登録（6時間 = 21600秒）
      const cacheEntries = {};
      rowsToAppend.forEach(function (item) {
        if (item.clientId) {
          cacheEntries['tasklogs_cid_' + item.clientId] = '1';
          acceptedIds.push(item.clientId);
        }
      });
      if (Object.keys(cacheEntries).length > 0) {
        cache.putAll(cacheEntries, 21600);
      }
    }

    // 初回のみ日次集計シートが無ければ自動生成
    if (!ss.getSheetByName(SHEET_SUMMARY)) {
      buildDailySummarySheet();
    }

    const shared = getSharedTasks();
    return createJsonResponse({
      status: 'ok',
      saved_count: rowsToAppend.length,
      duplicate_count: duplicateIds.length,
      accepted_ids: acceptedIds,
      spreadsheet_url: ss.getUrl(),
      tasks: shared.tasks,
      tasks_updated_at: shared.tasks_updated_at,
      timestamp: nowText,
    });
  } catch (err) {
    return createJsonResponse({
      status: 'error',
      message: err && err.message ? err.message : String(err),
    });
  } finally {
    try {
      lock.releaseLock();
    } catch (_) {
      // ignore
    }
  }
}

/**
 * 初回セットアップ / 手動実行用関数
 * 「ログ」シートと「日次集計」シートを整備します。
 */
function setupSheets() {
  const ss = getTargetSpreadsheet();
  if (!ss) {
    throw new Error('スプレッドシートが見つかりません。シートの「拡張機能 → Apps Script」から実行するか、Code.gs 上部の SPREADSHEET_ID を設定してください。');
  }
  ensureLogSheet(ss);
  buildDailySummarySheet();
  try {
    ss.toast('「ログ」シートと「日次集計」シートのセットアップが完了しました。', 'TaskLogs', 5);
  } catch (_) {
    Logger.log('「ログ」シートと「日次集計」シートのセットアップが完了しました。');
  }
}

/**
 * 「ログ」シートを取得（なければ新規作成してヘッダー整形）
 */
function ensureLogSheet(ss) {
  let sheet = ss.getSheetByName(SHEET_LOG);
  if (!sheet) {
    sheet = ss.insertSheet(SHEET_LOG);
  }

  if (sheet.getLastRow() === 0) {
    sheet.getRange(1, 1, 1, LOG_HEADERS.length).setValues([LOG_HEADERS]);
    const headerRange = sheet.getRange(1, 1, 1, LOG_HEADERS.length);
    headerRange
      .setBackground('#1F2937')
      .setFontColor('#FFFFFF')
      .setFontWeight('bold')
      .setHorizontalAlignment('center')
      .setVerticalAlignment('middle');
    sheet.setRowHeight(1, 30);
    sheet.setFrozenRows(1);

    // 列幅を見やすく調整
    const widths = [110, 110, 130, 260, 100, 100, 120, 160];
    widths.forEach(function (w, idx) {
      sheet.setColumnWidth(idx + 1, w);
    });
  }
  return sheet;
}

/**
 * 「日次集計」シートを数式付きで生成・更新
 * B2セルの日付を変更することで任意の日付を集計できます（初期値は本日 =TODAY()）。
 */
function buildDailySummarySheet() {
  const ss = getTargetSpreadsheet();
  if (!ss) {
    throw new Error('スプレッドシートが見つかりません。Code.gs 上部の SPREADSHEET_ID を設定してください。');
  }
  ensureLogSheet(ss);

  let sheet = ss.getSheetByName(SHEET_SUMMARY);
  if (!sheet) {
    sheet = ss.insertSheet(SHEET_SUMMARY);
  } else {
    sheet.clear();
  }

  // タイトル
  sheet.getRange('A1:E1').merge().setValue('TaskLogs 日次集計レポート');
  sheet
    .getRange('A1:E1')
    .setBackground('#111827')
    .setFontColor('#FFFFFF')
    .setFontSize(14)
    .setFontWeight('bold')
    .setHorizontalAlignment('left')
    .setVerticalAlignment('middle');
  sheet.setRowHeight(1, 38);

  // 対象日 & 全体サマリー
  sheet.getRange('A2').setValue('集計対象日').setFontWeight('bold').setBackground('#E5E7EB');
  sheet.getRange('B2').setFormula('=TODAY()').setNumberFormat('yyyy/mm/dd').setBackground('#FEF3C7').setFontWeight('bold');
  sheet.getRange('C2').setValue('合計（分）').setFontWeight('bold').setBackground('#E5E7EB');
  sheet.getRange('D2').setFormula('=SUMIFS(\'ログ\'!G:G,\'ログ\'!A:A,B2)').setNumberFormat('0.00').setFontWeight('bold');
  sheet.getRange('E2').setFormula('=TEXT(D2/1440,"[h]:mm:ss")').setFontWeight('bold').setHorizontalAlignment('center');
  sheet.getRange('A2:E2').setBorder(true, true, true, true, true, true, '#D1D5DB', SpreadsheetApp.BorderStyle.SOLID);

  sheet.getRange('A3').setValue('※B2の日付を書き換えると過去日も集計できます。').setFontColor('#6B7280').setFontSize(9);

  // ===== タスク区分別 集計 =====
  sheet.getRange('A5:E5').merge().setValue('1. タスク区分別 合計');
  sheet
    .getRange('A5:E5')
    .setBackground('#374151')
    .setFontColor('#FFFFFF')
    .setFontWeight('bold')
    .setVerticalAlignment('middle');
  sheet.setRowHeight(5, 26);

  const taskHeader = [['タスク区分', '件数', '合計（分）', '合計（時間）', '割合']];
  sheet.getRange('A6:E6').setValues(taskHeader).setBackground('#E5E7EB').setFontWeight('bold').setHorizontalAlignment('center');

  // 「ログ」シート上の全タスク区分を自動抽出し、未記録の標準タスクも重複なく表示したい場合:
  // シンプルかつ確実に動作するUNIQUE + 標準タスク行の数式を配置
  sheet.getRange('A7').setFormula(
    '=IFERROR(SORT(UNIQUE(FILTER(\'ログ\'!C2:C,\'ログ\'!A2:A=B2,\'ログ\'!C2:C<>""))),"(記録なし)")'
  );

  // 最大30行分の集計数式をあらかじめ設定
  const taskFormulaRows = [];
  for (let r = 7; r <= 36; r++) {
    taskFormulaRows.push([
      '=IF(OR(A' + r + '="",A' + r + '="(記録なし)"),"",COUNTIFS(\'ログ\'!$A:$A,$B$2,\'ログ\'!$C:$C,A' + r + '))',
      '=IF(OR(A' + r + '="",A' + r + '="(記録なし)"),"",SUMIFS(\'ログ\'!$G:$G,\'ログ\'!$A:$A,$B$2,\'ログ\'!$C:$C,A' + r + '))',
      '=IF(OR(A' + r + '="",A' + r + '="(記録なし)"),"",C' + r + '/60)',
      '=IF(OR(A' + r + '="",A' + r + '="(記録なし)",$D$2=0),"",C' + r + '/$D$2)',
    ]);
  }
  sheet.getRange('B7:E36').setValues(taskFormulaRows);
  sheet.getRange('B7:B36').setNumberFormat('0');
  sheet.getRange('C7:D36').setNumberFormat('0.00');
  sheet.getRange('E7:E36').setNumberFormat('0.0%');
  sheet.getRange('A6:E36').setBorder(true, true, true, true, true, true, '#E5E7EB', SpreadsheetApp.BorderStyle.SOLID);

  // ===== 案件名・メモ別 集計 =====
  sheet.getRange('G5:K5').merge().setValue('2. 案件名・メモ別 合計');
  sheet
    .getRange('G5:K5')
    .setBackground('#374151')
    .setFontColor('#FFFFFF')
    .setFontWeight('bold')
    .setVerticalAlignment('middle');

  const projHeader = [['案件名・メモ', '件数', '合計（分）', '合計（時間）', '割合']];
  sheet.getRange('G6:K6').setValues(projHeader).setBackground('#E5E7EB').setFontWeight('bold').setHorizontalAlignment('center');

  // 案件名が空欄のものは「(未入力)」として集計されるようARRAYFORMULAを使用
  sheet.getRange('G7').setFormula(
    '=IFERROR(SORT(UNIQUE(FILTER(IF(\'ログ\'!D2:D="","(未入力)",\'ログ\'!D2:D),\'ログ\'!A2:A=B2))),"(記録なし)")'
  );

  const projFormulaRows = [];
  for (let r = 7; r <= 36; r++) {
    projFormulaRows.push([
      '=IF(OR(G' + r + '="",G' + r + '="(記録なし)"),"",IF(G' + r + '="(未入力)",COUNTIFS(\'ログ\'!$A:$A,$B$2,\'ログ\'!$D:$D,""),COUNTIFS(\'ログ\'!$A:$A,$B$2,\'ログ\'!$D:$D,G' + r + ')))',
      '=IF(OR(G' + r + '="",G' + r + '="(記録なし)"),"",IF(G' + r + '="(未入力)",SUMIFS(\'ログ\'!$G:$G,\'ログ\'!$A:$A,$B$2,\'ログ\'!$D:$D,""),SUMIFS(\'ログ\'!$G:$G,\'ログ\'!$A:$A,$B$2,\'ログ\'!$D:$D,G' + r + ')))',
      '=IF(OR(G' + r + '="",G' + r + '="(記録なし)"),"",I' + r + '/60)',
      '=IF(OR(G' + r + '="",G' + r + '="(記録なし)",$D$2=0),"",I' + r + '/$D$2)',
    ]);
  }
  sheet.getRange('H7:K36').setValues(projFormulaRows);
  sheet.getRange('H7:H36').setNumberFormat('0');
  sheet.getRange('I7:J36').setNumberFormat('0.00');
  sheet.getRange('K7:K36').setNumberFormat('0.0%');
  sheet.getRange('G6:K36').setBorder(true, true, true, true, true, true, '#E5E7EB', SpreadsheetApp.BorderStyle.SOLID);

  // ===== 担当者別 参考集計 =====
  sheet.getRange('A38:E38').merge().setValue('3. 担当者別 合計');
  sheet
    .getRange('A38:E38')
    .setBackground('#4B5563')
    .setFontColor('#FFFFFF')
    .setFontWeight('bold')
    .setVerticalAlignment('middle');
  sheet.setRowHeight(38, 24);

  sheet.getRange('A39:E39').setValues([['担当者', '件数', '合計（分）', '合計（時間）', '割合']]).setBackground('#E5E7EB').setFontWeight('bold').setHorizontalAlignment('center');
  sheet.getRange('A40').setFormula(
    '=IFERROR(SORT(UNIQUE(FILTER(\'ログ\'!B2:B,\'ログ\'!A2:A=B2,\'ログ\'!B2:B<>""))),"(記録なし)")'
  );

  const userFormulaRows = [];
  for (let r = 40; r <= 54; r++) {
    userFormulaRows.push([
      '=IF(OR(A' + r + '="",A' + r + '="(記録なし)"),"",COUNTIFS(\'ログ\'!$A:$A,$B$2,\'ログ\'!$B:$B,A' + r + '))',
      '=IF(OR(A' + r + '="",A' + r + '="(記録なし)"),"",SUMIFS(\'ログ\'!$G:$G,\'ログ\'!$A:$A,$B$2,\'ログ\'!$B:$B,A' + r + '))',
      '=IF(OR(A' + r + '="",A' + r + '="(記録なし)"),"",C' + r + '/60)',
      '=IF(OR(A' + r + '="",A' + r + '="(記録なし)",$D$2=0),"",C' + r + '/$D$2)',
    ]);
  }
  sheet.getRange('B40:E54').setValues(userFormulaRows);
  sheet.getRange('B40:B54').setNumberFormat('0');
  sheet.getRange('C40:D54').setNumberFormat('0.00');
  sheet.getRange('E40:E54').setNumberFormat('0.0%');
  sheet.getRange('A39:E54').setBorder(true, true, true, true, true, true, '#E5E7EB', SpreadsheetApp.BorderStyle.SOLID);

  // 列幅調整
  sheet.setColumnWidth(1, 160);
  sheet.setColumnWidth(2, 95);
  sheet.setColumnWidth(3, 100);
  sheet.setColumnWidth(4, 105);
  sheet.setColumnWidth(5, 85);
  sheet.setColumnWidth(6, 28);
  sheet.setColumnWidth(7, 220);
  sheet.setColumnWidth(8, 70);
  sheet.setColumnWidth(9, 100);
  sheet.setColumnWidth(10, 105);
  sheet.setColumnWidth(11, 85);

  sheet.setFrozenRows(2);
}

/**
 * 受信ペイロードをレコード配列に正規化
 */
function normalizeRecords(payload) {
  if (!payload) return [];
  if (Array.isArray(payload)) return payload;
  if (Array.isArray(payload.records)) return payload.records;
  if (typeof payload === 'object') return [payload];
  return [];
}

/**
 * 1レコードを「ログ」シート用の8列配列へ変換
 */
function buildLogRow(rec, nowText) {
  const dateText = rec.date || '';
  const user = rec.user || '';
  const task = rec.task || 'その他';
  const memo = rec.memo || '';
  const startTime = rec.start_time || '';
  const endTime = rec.end_time || '';
  let durationMin = 0;

  if (typeof rec.duration_minutes === 'number' && isFinite(rec.duration_minutes)) {
    durationMin = Math.round(rec.duration_minutes * 100) / 100;
  } else if (rec.duration_minutes !== undefined && rec.duration_minutes !== null && rec.duration_minutes !== '') {
    const parsed = Number(rec.duration_minutes);
    if (isFinite(parsed)) {
      durationMin = Math.round(parsed * 100) / 100;
    }
  } else if (rec.duration_seconds !== undefined && rec.duration_seconds !== null) {
    const sec = Number(rec.duration_seconds);
    if (isFinite(sec)) {
      durationMin = Math.round((sec / 60) * 100) / 100;
    }
  }

  return [dateText, user, task, memo, startTime, endTime, durationMin, nowText];
}

/**
 * 対象スプレッドシートを取得（コンテナバインド優先、未設定時は SPREADSHEET_ID を参照）
 */
function getTargetSpreadsheet() {
  let ss = null;
  try {
    ss = SpreadsheetApp.getActiveSpreadsheet();
  } catch (_) {
    ss = null;
  }
  if (ss) return ss;

  const idFromConst = String(SPREADSHEET_ID || '').trim();
  const idFromProps = String(PropertiesService.getScriptProperties().getProperty('SPREADSHEET_ID') || '').trim();
  const targetId = idFromConst || idFromProps;
  if (targetId) {
    return SpreadsheetApp.openById(targetId);
  }
  return null;
}

/**
 * 日時をタイムゾーンに合わせて整形
 */
function formatDateTime(date) {
  let tz = 'Asia/Tokyo';
  try {
    const ss = getTargetSpreadsheet();
    if (ss) {
      tz = ss.getSpreadsheetTimeZone() || 'Asia/Tokyo';
    }
  } catch (_) {
    tz = 'Asia/Tokyo';
  }
  return Utilities.formatDate(date, tz, 'yyyy/MM/dd HH:mm:ss');
}

/**
 * 共通タスク項目一覧を PropertiesService から取得
 */
function getSharedTasks() {
  try {
    const props = PropertiesService.getScriptProperties();
    const raw = props.getProperty(PROP_TASKS);
    const updatedRaw = props.getProperty(PROP_TASKS_UPDATED_AT);
    const updatedAt = updatedRaw ? Number(updatedRaw) || 0 : 0;
    if (!raw) {
      return { tasks: [], tasks_updated_at: 0 };
    }
    const parsed = JSON.parse(raw);
    if (!Array.isArray(parsed)) {
      return { tasks: [], tasks_updated_at: 0 };
    }
    const cleaned = parsed
      .map(function (t) { return String(t || '').trim(); })
      .filter(function (t) { return t.length > 0; });
    return { tasks: cleaned, tasks_updated_at: updatedAt };
  } catch (_) {
    return { tasks: [], tasks_updated_at: 0 };
  }
}

/**
 * 共通タスク項目一覧を PropertiesService に保存（タイムスタンプが新しい場合のみ上書き）
 */
function saveSharedTasks(rawTasks, rawUpdatedAt) {
  if (!Array.isArray(rawTasks)) {
    return getSharedTasks();
  }
  const cleaned = rawTasks
    .map(function (t) { return String(t || '').trim(); })
    .filter(function (t) { return t.length > 0; });
  if (cleaned.length === 0) {
    return getSharedTasks();
  }

  const incomingTs = Number(rawUpdatedAt);
  const ts = isFinite(incomingTs) && incomingTs > 0 ? incomingTs : Date.now();
  const current = getSharedTasks();

  if (ts < current.tasks_updated_at) {
    return current;
  }

  const props = PropertiesService.getScriptProperties();
  props.setProperties({
    [PROP_TASKS]: JSON.stringify(cleaned),
    [PROP_TASKS_UPDATED_AT]: String(ts),
  });
  return { tasks: cleaned, tasks_updated_at: ts };
}

/**
 * JSONレスポンス生成
 */
function createJsonResponse(obj) {
  return ContentService.createTextOutput(JSON.stringify(obj)).setMimeType(
    ContentService.MimeType.JSON
  );
}
