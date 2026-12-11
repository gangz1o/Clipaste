## 本次更新

本版修复从历史记录粘贴文件失败的问题，并支持一次粘贴或拖拽多个选中的项目。

- **从历史记录粘贴文件**：在 Finder 中复制的文件（例如下载文件夹里的视频）过一段时间后再从 Clipaste 粘贴，目标 App 会打不开文件。现在复制文件时会保存访问授权，之后从历史记录粘贴也能正常交给目标 App。此前已存在的文件记录不受影响，按原方式粘贴。
- **多选后双击或回车粘贴全部**：选中多个项目后双击或按回车，会粘贴全部选中项，而不是只粘贴一项。全是文件时粘贴所有文件，全是图片时粘贴所有图片，混合内容则按显示顺序合并为文本，项目之间空一行，与「合并并复制」一致。
- **多选后拖拽全部**：从多选中的项目开始拖拽，会一次带出全部选中项，可拖到 Finder、聊天窗口或编辑器。拖到分组上时，所有项目都会加入该分组。
- **说明**：在多选状态下单击其中一项，选择会在系统双击间隔之后才缩小为这一项，以便双击能粘贴全部。

## What's New

This release fixes pasting files from history and lets you paste or drag several selected items at once.

- **Pasting files from history**: Files copied in Finder (such as a video in Downloads) could not be opened by the target app when pasted from Clipaste later. Clipaste now saves access to each copied file, so pasting it from history works. Existing file records keep the previous behavior.
- **Double-click or Return pastes the whole selection**: With several items selected, double-clicking or pressing Return pastes all of them instead of one. All files paste as files, all images paste as images, and mixed selections are merged into text in display order with a blank line between items, matching Merge and Copy.
- **Drag the whole selection**: Dragging from an item in a multi-selection carries every selected item to Finder, chat apps, or editors. Dropping on a group adds all of them to it.
- **Note**: A single click on an item inside a multi-selection narrows the selection only after the system double-click interval, so a double-click can still paste everything.

