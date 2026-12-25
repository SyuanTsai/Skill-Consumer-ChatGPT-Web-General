# Skill-Consumer-ChatGPT-Web-General 流程圖

依 [main 的 42626689](https://github.com/SyuanTsai/Skill-Consumer-ChatGPT-Web-General/tree/42626689df27a1a745199b40b35b955a8653ec42) 靜態整理主要操作與分支，未實際執行外部操作。圖中省略部分例外處理，完整條件請見各節來源。

## 重構觀察

清單限定 `plan-production-change`、`verify-data-access-performance`、`investigate-datadog-logs`、`manage-ai-memory`。變更清單前先核對中央 Catalog 與 Lock。

## Web 套件建置與驗證

[catalog/group-selection.json](../catalog/group-selection.json) · [建置說明](../README.md)

```mermaid
flowchart TD
  A["讀取群組允許清單"]
  B["讀取中央 Catalog 與 Lock"]
  C{"核對來源 commit、封存檔與套件雜湊"}
  X["停止封裝並回報差異"]
  F["建置 Web 套件"]
  G{"讀回並比對輸出"}
  H["產出本機驗證結果"]
  A --> B
  B --> C
  C -->|不符| X
  C -->|符合| F
  F --> G
  G -->|失敗| X
  G -->|通過| H
```

<details>
<summary>階段速查｜讀取、執行、產出</summary>

|階段|讀取|執行|產出|
|---|---|---|---|
|選取|group-selection.json|解析允許清單|套件識別碼|
|驗證|來源與版本記錄|核對來源與套件雜湊|通過或阻擋|
|建置|已驗證來源|封裝並讀回|Web套件與驗證結果|

</details>
