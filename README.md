# Golem

個人助理。核心用 Gleam 寫，功能是跑在 WASM 裡的 plugin。規格見「Golem 規格 v2：核心、primitive 與 plugin」。

目前完成第一版實作順序的**第 1 步：事件紀錄、核心迴圈和 WASM 的執行**。

## 資料夾

| 路徑 | 內容 |
|---|---|
| `core/` | Gleam 的核心 |
| `sdk/` | Rust 的 plugin SDK（`golem_sdk`） |
| `plugins/echo/` | 第 1 步的測試 plugin，用來走過核心迴圈的每一條路 |
| `plugins/homework/` | 規格裡的例子 |
| `schema/` | JSON 格式的唯一定義和範例檔。Gleam 和 Rust 都用它跑測試 |

## 開始

```sh
nix develop            # 或 direnv allow
mix local.hex --force  # 只要做一次：Gleam 用 mix 編 Wasmex
cargo build --release --target wasm32-unknown-unknown
cargo test
cd core && gleam test
```

試用：

```sh
cd core
gleam run -- dev --db golem.db ../plugins/echo ../plugins/homework
```

打的每一行都是主對話裡的一則 `UserMessage`。`echo` 的特殊指令：

| 打的字 | echo 做什麼 |
|---|---|
| 任何字 | `Tell` 回來，再 `Emit` `echo.heard` |
| `/timer 2026-12-18T09:00:00Z` | `SetTimer` |
| `/query 2027-01-01T00:00:00Z` | `Query` `homework.due_soon` |
| `/forbidden` | `UseTool gmail.send`，宣告沒寫，整批被拒 |
| `/panic`、`/loop`、`/many` | trap、fuel 用完、超過 32 個 `Command` |

Shell 裡還有 `:log`、`:trace <command id>`、`:replay <plugin>`、`:plugins`。不開 shell 時也能用：`gleam run -- log`、`trace`、`replay`、`plugins`。

## 第 1 步做了什麼

- **事件紀錄**：一個 SQLite 檔，WAL 模式。`log` 只往後加，記 `EventReceived`、`UpdateRan`、`GateDecided`、`CommandExecuted`、`PluginChanged`。事件的 id 就是它在 `log` 的序號。
- **核心迴圈**：每個 plugin 一個 BEAM process，照序號一次處理一個事件。新的狀態和這批 `Command` 在同一筆交易裡寫入。
- **WASM**：Wasmex 跑在核心的 BEAM 裡。沒有匯入的模組才能載入；每次呼叫一個新的 store 和實例；fuel 和 64 MiB 記憶體上限；模組依 hash 快取。
- **檢查**：格式、狀態 1 MiB、最多 32 個 `Command`、每個都要在宣告裡。一個不合格，整批不執行，狀態不變。
- **閘門**：第 1 條規則（宣告）和第 2 條（`External` 一律問）。第 3 條在第 3 步接上工具伺服器後才完整。
- **系統內的 `Command`**：`Tell`、`SetTimer`、`Emit`、`Query` 能用。其他的回傳 `CommandDone` 錯誤，寫明第幾步才有。
- **重啟**：還沒過閘門的重做；過了閘門沒做完的，`ReadOnly` 和 `Reversible` 重做，其他的標成「不確定」並通知；沒處理的事件補送；錯過的計時器補發。
- **追蹤和重播**：`trace` 從一個 `Command` 走回起點，`replay` 從最新的快照重跑 `update`，比對紀錄。

## 我自己決定、規格沒寫清楚的地方

請看過，不對就改。

1. **宣告多了幾個欄位**：`uses.ask`、`uses.infer`、`uses.emits`、`subscribes.topics`、`subscribes.feeds`。`uses.all_plugin_tools` 是對話 plugin 的特別權限。
2. **指定給某個 plugin 的事件一定送到**：`CommandDone`、`TimerFired`、`ToolCalled`、`UserAction` 不看 `subscribes.events`。`subscribes.events` 只管廣播的 `UserMessage`。
3. **`Command` 的 id 是 `<事件>/<plugin>/<順序>`**：規格只寫事件和順序，但同一個事件會給好幾個 plugin，所以加上 plugin。
4. **`query` 沒有時鐘**：它只拿到狀態。要「七天內到期」，時間由呼叫的一方放在參數裡（`homework.due_soon` 收 `before`）。
5. **計時器的事件 `origin` 是 `FromSystem`**，`cause` 指向設它的那個事件。所以到期提醒算主動訊息。
6. **卡片的格式先用 `{title, body, choices}`**，第 3 步做卡片時再定。
7. **plugin 現在由使用者直接載入**（`dev` 後面的資料夾）。第 4 步換成 propose、編譯、檢查、shadow、批准。
8. `log` 以外另有三張索引表：`event_targets`、`commands`、`timers`。它們都能從 `log` 重建，只是讓重啟和計時器簡單。

## 下一步

第 2 步：`RunAgent`、`Infer`（`claude -p`）和對話 plugin。
