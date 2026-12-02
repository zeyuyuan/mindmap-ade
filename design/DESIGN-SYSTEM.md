# Design System

This document is the source of truth for app-owned design tokens. The Swift declarations mirror the values defined here.

## System Appearance

- Use standard macOS window chrome, system typography, controls, materials, and semantic colors.
- The canvas uses a clean solid surface (`canvasBackgroundColor`: pure white in light mode, deep slate in dark mode) behind softly elevated topic cards (`cardBackgroundColor`, `rootCardBackgroundColor`, `leafCardBackgroundColor`).
- Every custom surface, border, and connector color provides four adaptive values: light, dark, high-contrast light, and high-contrast dark.
- Follow the system accent color.
- Use native control sizing rather than iOS typography or touch-target dimensions.
- The title bar holds the board name, system sidebar toggle, and Find Topics. Floating Liquid Glass pills anchored to the bottom of the canvas hold contextual status/feedback and compact zoom/fit controls (`−`, magnification reset, `+`, Fit Content). Find Topics floats over the top-trailing corner of the canvas as a Liquid Glass popover card without shifting the canvas.

## Layout Tokens

Defined in `Sources/MindmapADE/UI/WindowLayout.swift`:

| Token | Value | Use |
| --- | --- | --- |
| `defaultWidth` | 1000 pt | Initial window width |
| `defaultHeight` | 680 pt | Initial window height |
| `minimumWidth` | 640 pt | Minimum usable window width |
| `minimumHeight` | 440 pt | Minimum usable window height |

The window can grow freely and uses the system's window restoration behavior.

## Topic and Tree Tokens

Defined in `Sources/MindMapCore/Layout.swift`, in `MapMetrics`. Sizes are world-coordinate points and do not change when the camera zooms.

| Token | Value | Use |
| --- | --- | --- |
| `fontSize` | 13 pt | System body text (`medium` at depth 1, `regular` at depth 2+, `semibold` for resource titles) |
| `rootFontSize` | 14 pt | Semibold root text topic title |
| `minimumNodeWidth` | 96 pt | Minimum topic width |
| `maximumTextWidth` | 220 pt | Text wrapping width |
| `minimumNodeHeight` | 36 pt | Minimum text topic height |
| `noteSize` | 192 × 160 pt | Base size of a canvas note, including room for its first tag row. Additional tag or header rows extend the paper downward |
| `resourceMinimumWidth` / `resourceHeight` | 204 / 52 pt | Resource cards with an icon, title, and type or status |
| `resourceDetailHeight` | 16 pt | Secondary line for a resource card |
| `resourceIconSize` / `resourceIconGap` | 28 / 8 pt | Leading resource icon tile and space between the tile and the text |
| `maximumTextHeight` | 144 pt | Maximum nonediting text preview height |
| `horizontalPadding` / `verticalPadding` | 12 / 8 pt | Topic content insets |
| `cappedTextTrailingPadding` | 20 pt | Trailing inset at the text height limit, with room for a native vertical scrollbar |
| `horizontalGap` / `verticalGap` | 64 / 16 pt | Parent-to-child and sibling-subtree separation |
| `rootGap` | 64 pt | Separation when adding a root after an existing tree |

Sticky notes use `CanvasStyle.noteRadius` (4 pt) and `notePaperColor` in both the preview and the editor. The paper's sRGB values are (1, 0.94, 0.72) in light mode and (0.32, 0.27, 0.14) in dark mode. Increased contrast uses (1, 0.91, 0.60) and (0.26, 0.21, 0.10), respectively. The top strip (`noteHeaderHeight`, 20 pt) holds a centered `noteGripSize` (24 × 2 pt) in tertiary label color. The compact editor's trailing system button expands the same paper to `expandedNoteSize` (up to 600 × 480 pt), with a 16 pt `expandedNoteMargin` and 48 pt `expandedNoteBottomInset` above the floating controls. The area below the grip belongs to the Markdown body in both sizes. The note’s canvas menu offers editing, expansion, clipboard actions, duplication, and deletion. Notes sit above all branches. Successive keyboard-created notes cascade by `noteCascadeOffset` (20 pt) from the selected visible note.

The editor and preview share `DocumentPresentation` typography. Use 13 pt system body, semibold headings at 20, 16, and 14 pt, and system monospace for code. Blocks have 4 pt paragraph spacing, 16 pt hanging indents for lists and quotes, 8 pt vertical padding, and a 20 pt leading and trailing gutter. Use system link color, secondary label color for quotes and completed tasks, and a strike through completed task text. The leading gutter reveals the current block's 10 pt drag handle at 55% opacity. A 4 pt drag threshold reveals a 2 pt system accent insertion line. Render the paper on the canvas at world scale and its expanded surface at system scale.

Empty ordinary topics display the secondary placeholder “New topic” and use plain text. Center the typographic line box for single-line topics and the empty editor. Place multiple lines from the top inset, including explicit blank lines. Complete text is retained even when the preview is clipped. Text and visible markers determine card width. Branch controls sit outside the card.

Center each column of a two-sided tree vertically on its root. Use the same horizontal and vertical gaps on both sides. Child connectors leave the parent’s outward edge and meet the child’s inward edge. Fold controls and Agent summaries follow the outward edge. Card text, icons, and tags keep their reading order.

### Node markers

For a selection of map topics, the native context menu starts with a horizontal palette of three frequently used markers and an ellipsis. These image-only commands have English tooltips and accessibility labels. Each button draws the glyph at a fixed size on the display's pixel grid. Hovering or focusing an available shortcut draws a thin neutral underline. An applied shortcut has a thicker accent underline, split into two dashes when only some selected nodes have the marker. This underline extends slightly under the pointer or keyboard focus. The same applied marks appear in the priority and icon grids. The area behind each glyph stays transparent throughout menu tracking.

The ellipsis opens a rounded child panel beside the node. Clicking a marker on a card opens its category directly. The panel uses the system popover material, a one-pixel separator stroke and the system window shadow. It moves to the other side near a window edge. Escape and clicks outside dismiss it. Tags use a native search field and a checkmarked list. Priority shows four labeled circles in one row. Icons use a four-column grid with English names on hover. Each click toggles one icon and keeps the picker open. A mixed choice applies to the full selection. Clear Icons removes all decorative icons in one edit.

| Swift token | Size | Use |
| --- | --- | --- |
| `MarkerGeometry.disc` | 16 pt | Visible extent of canvas priority badges and leading icons, and the minimum chip height |
| `pickerGlyph` / `shortcutSize` / `selectionMark` | 20 / 24 / 12 × 2 pt | Glyph extent in the picker, shortcuts, and slash suggestions, shortcut artwork height including its underline, and applied underline size. Focus uses an 8 × 1 pt neutral line for available shortcuts and a 16 × 2 pt accent line for applied shortcuts |
| `panelGap` / `panelRadius` | 8 / 12 pt | Clearance from the node or screen edge and outer corner radius |
| `panelSurfaceOpacity` | 0.80 | System control background over popover material for legible glyphs on a busy map |
| `gap` / `MapMetrics.verticalPadding` | 4 / 8 pt | Spacing between chips and rows, and clearance below the final row |
| `fontSize` / `tagGlyph` | 11 / 10 pt | Tag label size and visible extent of its colored icon. Center the icon with 3 pt above and below in a single-line chip. Long names wrap inside their chip when they exceed the available width |
| `CanvasStyle.commandPickerWidth` / `MarkerGeometry.pickerRowHeight` | 264 / 28 pt | Marker picker and slash suggestion width, and marker picker row height |
| `pickerInset` / `iconCellHeight` / `choiceRadius` | 12 / 36 / 8 pt | Panel inset, icon cell height, and grid hover radius |

Priority starts the title with a solid circle and centered semibold P0–P3 code. Decorative icons follow in selection order and share the vertical center of the title block with the priority badge. Resource icons align beside the title and subtitle together. All tags flow in their saved order below the content, starting at the leading padding on each row. A topic can widen to fit its longest chip up to the standard text width. Extra rows add height below the title. `CanvasStyle.priorityColors` provides the following fill and lettering pairs.

| Code | Light fill / lettering | Dark fill / lettering |
| --- | --- | --- |
| P0 | `#B62C40` / `#FFFFFF` | `#FC96A2` / `#531222` |
| P1 | `#F2BF63` / `#442F09` | `#F5C276` / `#422C09` |
| P2 | `#32649E` / `#FFFFFF` | `#91BFF4` / `#153453` |
| P3 | `#5C6470` / `#FFFFFF` | `#B5BECA` / `#293441` |

Increased contrast uses pure white or black priority lettering and a visible contour around tag capsules. Every tag uses the same symbol and tint in the menu, picker, and canvas. Its canvas capsule pairs the symbol with the label over a 5.5% label-color fill in light appearance or 10% in dark appearance. Scale symbols by their visible outline, preserve their aspect ratio, and center them in the same square as a priority badge at that level. Bug uses a beetle outline and Blocked uses a prohibition sign. Their ink blends toward the system label color by 30% in light appearance, 22% in dark appearance and 55% with increased contrast. Built-in names, command suggestions and menu text use English. Custom tags display their author's spelling in every language. Resource cards keep their existing type symbol.

## Canvas and Chrome Tokens

Defined in `Sources/MindmapADE/UI/Canvas/CanvasStyle.swift`.

| Token | Value | Use |
| --- | --- | --- |
| `nodeRadius` / `rootNodeRadius` | 10 / 12 pt | Continuous squircle corners for standard/resource topics and root text topics |
| `resourceIconRadius` | 6 pt | Concentric continuous corners for the leading resource icon tile |
| `agentStatusDotSize` / `agentStatusDotGap` | 7 / 8 pt | Live status dot on Agent cards and spacing from the title |
| `borderWidth` / `selectedBorderWidth` | 1 / 1.5 pt | Normal and selected topic outlines |
| `edgeWidth` / `rootEdgeWidth` / `highlightedEdgeWidth` | 1.4 / 2 / 2 pt | Curved connector widths for standard branches, root branches, and the selected ancestor lineage |
| `viewportOverscan` | 160 pt | Preload margin outside the visible canvas |
| `fitPadding` / `minimumFitPadding` / `fitPaddingFraction` | 64 pt / 16 pt / 0.10 | Fit and reveal padding uses a tenth of the canvas's shorter side, within these bounds |
| `dragThreshold` | 4 pt | Pointer travel before starting a drag |
| `dropHorizontalReach` / `dropVerticalReach` | 24 / 12 pt | Reach outside a topic for drag targets, capped at half the horizontal branch gap and the vertical branch gap in world coordinates |
| `dropOutlinePadding` / `dropOutlineWidth` | 4 / 2 pt | Inset and stroke width of the drop outline around a target topic |
| `draggedTopicOpacity` | 0.72 | Allows prospective drop targets to remain visible under the dragged branch |
| `cutTopicOpacity` | 0.50 | Marks the source topics while a branch move is waiting for its destination |
| `unfocusedBranchOpacity` | 0.24 | Cards and connectors outside the focused branch |
| `dragPanEdge` / `dragPanSpeed` | 36 pt / 680 pt per second | Edge zone and maximum speed for panning during a branch drag |
| `findBarWidth` / `findBarCornerRadius` / `findBarInset` | 340 / 14 / 12 pt | Floating Liquid Glass find card width, continuous corners, and viewport inset |
| `findBarPadding` / `findRowPadding` / `findRowCornerRadius` | 12 / 8 / 8 pt | Find bar insets, control spacing, and selected result pill corners |
| `findResultRowHeight` / `findResultsMaximumHeight` | 40 / 220 pt | Height of results with a title and path, and maximum height of their scroll area |
| `findSelectionOpacity` | 0.18 | System selection color behind the highlighted search result |
| `selectionOpacity` | 0.08 | Accent fill for selection and drop overlays |
| `resourceIconPointSize` | 15 pt | Symbol inside the resource icon tile |
| `activeAgentTintFraction` / `activeAgentDarkTintFraction` | 0.10 / 0.18 | System accent blended into the active Agent or Git Changes card background in light and dark mode |
| `activeAgentSymbol` / `activeGitChangesSymbol` | `terminal.fill` / `plusminus.circle.fill` | Active-pane SF Symbols for Agent and Git Changes cards |
| `diffAdditionOpacity` / `diffDeletionOpacity` / `diffHunkOpacity` | 0.14 / 0.14 / 0.08 | Semantic green, red, and accent row fills in the Git Changes diff viewer |
| `gitChangesListMinimumHeight` / `gitChangesDiffMinimumHeight` / `gitChangesListDefaultShare` | 88 / 120 pt / 0.36 | Vertical split bounds and default list share inside the Git Changes pane |
| `agentEditColor` / `agentEditTintFraction` | System green / 0.14 | Semantic color for recent Agent changes, blended over the current card background |
| `agentEditHighlightDuration` / `agentEditFadeDuration` | 6 / 2 s | Full green tint followed by a linear fade to the current card background |
| `formWidth` / `formMaximumBodyHeight` | 384 / 344 pt | Native node popover and its scrollable form body |
| `formPadding` / `formSpacing` / `formGroupSpacing` | 16 / 8 / 16 pt | Node form insets, related controls, and group spacing |
| `formFocusInset` | 8 pt | Room for system focus rings inside the form scroll clip |
| `formCompactSpacing` | 4 pt | Space between a label and its supporting text |
| `canvasMinimumWidth` / `terminalMinimumWidth` | 160 / 192 pt | Minimum pane widths when the board has room for both |
| `terminalResizeHandleWidth` / `terminalResizeStep` | 8 / 32 pt | Divider drag area and accessibility adjustment step |
| `editorMinimumHeight` / `editorMaximumHeight` | 36 world pt / 240 view pt | The editor starts at topic height and scrolls at the viewport height limit |
| `sidebarMinimumWidth` / `sidebarIdealWidth` / `sidebarMaximumWidth` | 180 / 208 / 280 pt | Native board sidebar sizing |
| `statusHorizontalPadding` / `statusVerticalPadding` | 16 / 8 pt | Pane header and workspace error bar padding |
| `floatingChromeInset` / `floatingControlSpacing` | 12 / 4 pt | Edge margin and control spacing for floating Liquid Glass canvas pills |
| `floatingPillHorizontalPadding` / `floatingPillVerticalPadding` | 10 / 6 pt | Internal padding for floating Liquid Glass pills |
| `textDetailScale` / `overviewBranchExtent` | 0.22 / 8 pt | Hide unreadably small text, shadows, and simplify subtrees whose projected bounds are tiny |
| `disclosureDiameter` / `disclosureGap` | 16 / 8 pt | External circular branch control on the outgoing connector, measured from the card’s outward edge |
| `disclosureHitPadding` / `disclosureGlyphRadius` | 4 / 3.5 pt | Extra pointer hit area and minus half-stroke length |
| `disclosureCountFontSize` / `disclosureCountPadding` | 10 / 5 pt | Monospaced semibold hidden-topic count and horizontal badge padding |
| `disclosureMaximumWidth` | 48 pt | Maximum count-badge width, derived from the parent-to-child gap minus the control gap and both hit insets |
| `agentSummaryGap` / `agentSummaryHeight` / `agentSummaryPadding` | 8 / 20 / 8 pt | Status badge beside the collapse count, with 11 pt monospaced-digit text |
| `agentSummaryDotSize` / `agentSummaryDotGap` | 6 / 5 pt | Leading semantic status dot inside the collapsed Agent summary pill |

`MapCamera.minimumScale` is 0.000001 and `maximumScale` is 4, allowing Fit Content to include very large maps. Sub-percent magnification displays fractional percentages. Editing below 75% aims for 100%; editing is capped at 150% and reduced as needed to fit the topic's width. Fit Content enlarges no further than 150%. Camera changes preserve their anchor. Native sidebar controls use system sizing.

Selection uses a 1.5 pt system accent outline and highlights the selected topic's ancestor connectors in `highlightedEdgeColor`. All cards use depth-tiered neutral shadows with a cached `shadowPath` and continuous corners. Shadows disappear below `textDetailScale`. Hovering a topic or disclosure control elevates its border and surface. Disable implicit layer animations during pointer manipulation.

During a branch drag, use the system accent to outline a prospective parent or draw a solid insertion line for a sibling. The floating status pill describes the result of releasing at the current point.

The board find bar floats over the top-trailing corner of the canvas using Liquid Glass. A result has its topic title and ancestor path inside a rounded selection pill. The canvas selection identifies the current result after jumping. In branch focus, keep the full map in view where space permits and dim unrelated topics and connections. The floating status pill offers Exit Focus.

Agent edits tint each directly changed topic for the hold and fade durations. The fade changes only the background color, including with Reduce Motion enabled. VoiceOver exposes the status on the topic. The floating status pill describes the latest Agent edit, including deletions, and shows the standard Undo shortcut when it would undo that edit.

The floating status pill distinguishes loading, saving, saved, failed, and read-only states, while collapsing gracefully on narrow canvas widths so floating controls never overlap. Place workspace errors below the split view so they do not cover the canvas chrome or sidebar controls. Undo a board deletion from the Edit menu. The sidebar’s Recently Deleted section lets people restore an individual board after relaunch.

Branch controls sit outside the card: minus collapses, a numeric badge expands. To reduce visual noise, expanded minus controls appear on pointer hover (bridging the gap between card and control) or single selection, while collapsed descendant-count pills remain visible at all times. A collapsed branch shows its total descendants, including descendants below other folded nodes, and excludes the topic itself. The badge widens for multiple digits without changing card width. Counts are derived once per layout snapshot and reused during camera movement. Hide controls below `textDetailScale`, matching the text detail level. Use the same geometry for drawing, pointer hit testing, and accessibility frames.

Place hidden Agent status beside the outermost collapsed branch that contains each Agent, styled with a leading semantic status dot and subtle tinted pill border. Show active, failed, and interrupted counts in text. One Agent is a direct jump, and several use a native menu.

Resource cards use a leading SF Symbol on a concentric (`resourceIconRadius`) soft-tinted semantic tile: blue for Projects, indigo for Worktrees, system accent for Agents, and orange for Git Changes. The Agent or Git Changes node whose right pane is open switches to a deeper accent-tinted tile with an accent-colored filled symbol (`terminal.fill` or `plusminus.circle.fill`) and a softly tinted card surface. Its highlight follows the pane independently of canvas selection and process status. Configured Agent cards display a top-trailing semantic status dot for running (green), failed (red), interrupted (orange), or stopped/exited (muted gray) runs. Git Changes subtitles color `+N` green and `-M` red. A Git Project shows its current branch beneath its name. A bound folder without Git shows its name centered beside the icon. An unbound Project keeps its Draft label. Worktree cards show their branch and directory name. Default Git Changes cards show `Git Changes` with the live working-tree and commit summary beneath; cross-repository or cross-worktree Git Changes cards show the repository folder name as the title and prefix the subtitle with its branch name. The enclosing Project or parent Worktree identifies a new checkout’s source. Hide the symbols and status dots with the text at overview zoom. Keep the popover anchored to the node at system control size. Close or Keep Draft keeps a new draft available to complete later. A new Worktree has a focused name field inside its card, with the generated branch name as the placeholder. Tab accepts the name. Return or leaving the field creates the checkout. Keep the terminal at its own text size inside the board window.

Lay out the native text editor in world coordinates at the topic's depth font size and scale the editor view with the camera. Use the draft dimensions to lay out the tree, including neighboring topics and connectors, as text changes. Keep the editor clipped to the space the current tree layout has assigned, including while a new layout is pending. Preserve the viewport when committing an inline text edit. Reserve space for empty and trailing lines so the insertion point stays visible. Scroll overflowing text within the topic and reserve the same trailing inset in the editor and preview. Keep native caret, selection, and input-method geometry in the same text-container coordinate system.

The right detail pane (Agent terminal or Git Changes) opens to the right of the canvas at half the board width. Keep its controls in the pane header, with icon buttons and help labels so they fit at the minimum window size. The divider adjusts the two pane widths without changing the terminal font size and displays a subtle accent grab indicator on hover or drag. Inside the Git Changes pane, a horizontal divider separates the changed files or commit list from the monospaced unified diff view.

## Topic Relationships

User-created topic relationships use a curved 1.5 pt stroke with a 4/4 dash, an 8 pt open arrowhead, and a 6 pt screen-space hit radius. `relationshipColor` uses sRGB (0.14, 0.44, 0.49) in light appearance and (0.48, 0.78, 0.81) in dark appearance. Increased contrast uses (0.06, 0.31, 0.35) and (0.69, 0.92, 0.94). The preview uses the system accent and outlines the destination card. A completed arrow starts without a label. Selection uses the system accent and the 2 pt highlighted stroke. Show one 8 pt circular handle at the selected curve’s midpoint, with a canvas-colored fill and a 1.5 pt accent outline. Keep the handle at a constant screen size while zooming. Set labels in 11 pt medium system type, 8 pt outside the curve, in a 20 pt high frame up to 176 pt wide. The native inline label field is 176 pt wide within the available viewport.

## Topic Boundaries

Draw a 1 pt solid outline with a transparent interior and a 12 pt corner radius. Leave 12 pt at the sides of the enclosed branches, 8 pt above and 4 pt below. Include folded branch badges in the enclosed area. Leave at least 4 pt between nested outlines and 8 pt above and below a titled inner outline. Use a 6 pt screen-space hit radius around the edge. The interior passes clicks through to the canvas and its topics.

`boundaryColor` uses sRGB (0.52, 0.49, 0.65) in light appearance and (0.59, 0.57, 0.70) in dark appearance. Increased contrast uses (0.33, 0.30, 0.46) and (0.79, 0.77, 0.90). Selection uses a 1.5 pt system accent outline. Set the optional title in 11 pt medium system type using the system label color, switching to the accent on selection. Place it on the top edge, 16 pt from the leading corner, with a 4 pt gap in the stroke on either side and a maximum width of 220 pt. Use the shared 176 pt native field for editing.

## Spacing

Use the BAMA 4 pt spacing system. Standard window margins are 20 pt, spacing between related controls is 8 pt, and spacing between groups is 20 pt. Add named spacing tokens when content first needs them; do not create a separate 8 pt grid.

## Validation

Review UI changes in a running macOS app in light and dark appearance, including the window's minimum size. Preserve native keyboard navigation, window controls, and accessibility behavior.
