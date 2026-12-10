---
name: weekly-review
description: 汇总本周日历、提醒与工作区笔记，生成一份结构化周报
when_to_use: 用户说「写周报」「总结这周」时
allowed-tools: calendar_list_events, reminders_list, list_files, read_file, write_file
---

# 周报流程

1. 先调用 `get_current_datetime` 确认今天日期。
2. 用 `calendar_list_events` 查看过去 7 天（分两次查，或让用户给范围）。
3. 用 `reminders_list` 找出未完成事项。
4. `list_files` 看 `notes/` 目录，读取最近修改的 2-3 个文件。
5. 用 `todo_write` 写出 4 步计划，然后逐步完成。

## 输出格式

```
# 周报 YYYY-Www

## 本周完成
- ...

## 进行中
- ...

## 风险 / 阻塞
- ...

## 下周计划
- ...
```

## 规则

- 只写有证据的事；日历里没有的不要编。
- 每条不超过两行。
- 最后用 `write_file` 存到 `reports/YYYY-Www.md`，并告诉用户路径。
- 不要发通知，不要创建日程。
