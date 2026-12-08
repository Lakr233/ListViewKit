# ListViewKit

[![CI](https://github.com/Lakr233/ListViewKit/actions/workflows/ci.yml/badge.svg)](https://github.com/Lakr233/ListViewKit/actions/workflows/ci.yml)

A lightweight, diffable, reusing list view for Swift, UIKit, and AppKit.

![Preview](./Resource/IMG_0BBF74B35BFB-1.jpeg)

Rows are measured only when they are needed. Everything else is corrected in
slices between frames, so opening a list, appending to it, and resizing it cost
about the same whether it holds ten rows or a hundred thousand.

## Requirements

- Swift 6.2+
- iOS 15.0+ / Mac Catalyst 15.0+ / macOS 12.0+ / tvOS 15.0+ / visionOS 1.0+
- No dependencies beyond [DisplayLink](https://github.com/Lakr233/DisplayLink), for frame timing.

## Installation

```swift
dependencies: [
    .package(url: "https://github.com/Lakr233/ListViewKit", from: "4.5.0"),
]
```

## Usage

A list owns its content. Declare the row types once, then hand it arrays.

```swift
struct Message: Identifiable, Hashable {
    let id: UUID
    var text: String
}

let list = ListView<Message>()

list.rows {
    ListRow(TextRow.self)
        .height { message, context in
            TextRow.height(for: message.text, width: context.width)
        }
        .configure { row, message, _ in
            row.show(message.text)
        }
}

list.apply(messages)
```

`TextRow` is your own `ListRowView` subclass. That is the whole setup: one
object, nothing to keep alive on the side.

### Several row types

Registrations are tried in declaration order and the first `when` match claims
the item, so the unconditional one goes last.

```swift
list.rows {
    ListRow(ImageRow.self)
        .when(\.isImage)
        .estimatedHeight(220)
        .height { message, context in message.aspectHeight(for: context.width) }
        .configure { row, message, _ in row.show(message.image) }

    ListRow(TextRow.self)
        .height { message, context in
            TextRow.height(for: message.text, width: context.width)
        }
        .configure { row, message, _ in row.show(message.text) }
}
```

### Changing the content

```swift
list.apply(messages, animated: true)  // replace everything, diffed
list.append(message)                  // add to the end, O(log n)
list.update(message)                  // one item changed, no diff
```

`apply` has to compare the whole array to find out what moved, which is O(n)
per call however little changed. For a chat client adding one message, use
`append`; for a streaming response rewriting one message, use `update`. Both
leave every other row untouched.

Items need unique, stable identifiers. Changing an item's hashable value is
what marks its row for refilling and re-measuring. An item that only moves
keeps its measured height, so loading a page of history above twenty thousand
rows measures the new page and nothing else. A mounted row that moves is still
configured again, because `context.index` has changed.

### Animations

The list animates what you asked it to animate, and nothing else.
`apply(_:animated: true)` slides the rows that stay to their new places and
brings the others in and out around them. A second reorder arriving while the
first is still running adds to it instead of replacing it, so the rows carry
their speed through the interruption rather than stopping dead and setting off
again.

Rows that come in between two rows that stay — a fold opening, a reply landing
in the middle — grow out of the seam between those two, each with its lower
edge on the row sliding away under it; rows that leave from between two that
stay close into the seam the same way, fading as they go. One spring moves all
of it, so no row is ever drawn over another. A row is clipped to its box while
the box opens, whatever it asks for the rest of the time. Everywhere else — the
ends of the list, or a row that takes another's place — insertions fade in and
removals fade out where they stand.

Everything else is layout, and layout does not animate. A row entering the
viewport is *placed*, not moved: one coming back from the reuse pool is still
sitting wherever its last item left it, and that is not a position worth
travelling from. The scroll offset behaves the same way — it animates only
while the list is driving it frame by frame, never as a side effect of the
content being re-measured.

This holds even when a list update runs inside an animation of your own, which
is what keyboard avoidance does:

```swift
UIView.animate(withDuration: 0.25) {
    self.list.frame = frameAboveTheKeyboard
    self.list.layoutIfNeeded()
}
```

The list's frame follows your curve, because you set it. The rows that scroll
into view during that same pass do not: they appear where they belong instead
of sliding in from the corner or from whichever item used that view last.
Calling `apply(_:animated: true)` from inside such a block still animates, on
the list's own curve.

To animate something inside a row with the same timing the list uses:

```swift
row.withAnimation { row.disclosure.isHidden = false }
```

### Rows

Subclass `ListRowView` and clear transient state in `prepareForReuse`:

```swift
final class TextRow: ListRowView {
    override func prepareForReuse() {
        super.prepareForReuse()
        imageTask?.cancel()
        imageTask = nil
        label.text = nil
    }
}
```

It is called before every configuration, including the first, so it must be
idempotent.

A height derived from `context.index` — a numbered row, say — has to be
declared, or the row keeps the height it was measured at when it moves:

```swift
ListRow(NumberedRow.self)
    .height { item, context in
        NumberedRow.height(for: "\(context.index). \(item.text)", width: context.width)
    }
    .heightDependsOnIndex()
```

The same goes for a self-sizing row whose constraints depend on the index.

### Auto Layout

The list writes `row.frame` and never reads a row's intrinsic size. Using Auto
Layout *inside* a row is fine — the list hands over a definite `bounds` to lay
out within.

A row registered **without** a `height` closure is measured from its own
constraints instead, on one hidden prototype per row type:

```swift
ListRow(CardRow.self)
    .estimatedHeight(80)
    .configure { row, item, context in
        row.title.text = item.title            // affects height
        guard context.purpose == .display else { return }
        row.avatar.load(item.avatarURL)        // does not
    }
```

Check `context.purpose` for anything that is not height: a full measurement
pass would otherwise fire one image request per row in the list.

Self-sizing costs one to two orders of magnitude more per row than a height
closure, so the scrollbar proportion converges as measurement catches up.
Prefer a height closure for lists in the thousands.

### Estimates

Until a row is measured it stands at `estimatedRowHeight` (44 by default), or
whatever its registration declared. Only the content height and the scroller
proportion depend on it, and only until measurement catches up — but a value
near the truth keeps the scroller steady.

### Loading history above

```swift
list.maintainsVisibleContentPosition = true   // false is the default
list.apply(olderMessages + list.content, animated: true)
```

Rows inserted or removed above the viewport normally move the rows on screen
with them. With this on, the offset takes up the change instead, and the rows
on screen stay exactly where they were, animated or not: only the scroller
shows the content grew. The new rows need no measuring up front: they go in at
their estimates, and measuring them later is absorbed the same way.

### Invalidating a row

When hosted or expandable content changes size without the item changing:

```swift
list.invalidateLayout(forRowWith: message.id)
```

Use `invalidateLayout()` only when every height may have changed, such as
after replacing global typography.

### Following streaming content

```swift
let shouldFollow = list.isScrolledToBottom(tolerance: 4)
list.append(message)

if shouldFollow, !list.isUserInteractingWithScroll {
    list.scrollToBottom(animated: false)
}
```

`isUserInteractingWithScroll` includes platform momentum but excludes
programmatic spring scrolling.

### Scrolling to a row

```swift
list.scrollToRow(at: 20, at: .middle)
list.scrollToRow(with: message.id, at: .nearest)
list.scrollToBottom()
```

An animated scroll heads for the row or the end, not for an offset worked out
when it started, so it lands there even when the rows on the way are still at
their estimates. `scrollToBottom(animated: false)` measures the rows the end
will show before it moves, last row first, and lands on the end as well. Scrolls animate only while the list is in a window: one still
running when the list leaves its window, or asked for before the list has one,
jumps to where it was going as the window changes.

### Making rows ready ahead of a scroll

A row is measured, built, filled in and laid out in the layout pass that
brings it into view, so the frame that uncovers it pays for all of it. For
cheap rows that is the right trade. For a row that typesets a document it is a
dropped frame, every time one comes into view.

```swift
list.preparationRange = .viewports(ahead: 3, behind: 1)   // .none is the default
```

With a range, the rows within that distance of the viewport, above and below,
are taken through the same steps before the scroll reaches them, and scrolling
to one only uncovers it:

- A row's measurement is one step and its mount another, so a row that is
  expensive both ways costs two short frames rather than one long one.
- While the list is still, the steps run a few milliseconds at a time until the
  range is ready. While it scrolls, only the rows about to come into view,
  half a viewport on, are worked on, in what is left of a frame after its
  commit: one step, or several while they stay cheap, and none in a frame
  whose own layout pass already had to measure or mount a row. The rest of
  the range waits for the list to stop.
- The side the list is heading for comes first, and can be given the longer
  reach: `ahead` is the way the list last scrolled, towards the end before it
  has scrolled at all, and the other way for a list standing at the edge it
  was heading for. `.viewports(1.5)` and `.points(1200)` reach the same
  distance both ways.

The work is not made smaller, only moved to where there is room for it, and a
step is as long as the row makes it: a row that takes fifteen milliseconds to
build still takes them, between two frames rather than inside one. What a
range buys is where they land. A reader scrolls, stops to read, and scrolls
on; with a few viewports ahead, the rows the next scroll will cross are built
while the list stands still. A scroll that outruns the range falls back to
the layout pass and costs what it cost without one.

A row can also split its own work. `prepare` is called for a row within the
range once it is measured and before it is mounted, as a step of its own, and
again in a later step for as long as it returns `true`:

```swift
ListRow(ArticleRow.self)
    .prepare { article, context in
        // One slice a call: build the view, then typeset it, then decode the image.
        ArticleRow.prepareNextPart(of: article, width: context.width)   // true while more is left
    }
    .configure { row, article, _ in row.show(article) }   // finds the work done, or does it
```

It is not called for a row the scroll reaches first, so the configuration
must still be able to do everything itself.

A height closure is told when the row it measures is about to be mounted, in
`context.willMount`: true for a row that has come into view or into the
range, false for the measurements the list makes in the background for every
row. A height that has to build something to answer, the row's own view
included, can keep it then and hand it to the row instead of building it
twice.

Rows made ready are mounted: `rowView(for:)` and `visibleRowViews` return them,
while `indicesForVisibleRows` still reports the viewport. They stay mounted
until they are a quarter of a viewport past the range, so the range is also
how much the list keeps: `.viewports(ahead: 3, behind: 1)` holds five screens
of rows where the default holds one. Four things are left out on purpose:

- A row that changes while it is kept past the viewport is recycled, and made
  ready again once it has held still for a quarter of a second. A reply being
  written is not typeset where nobody is looking.
- A row removed there leaves without an animation, as one that was never
  mounted does.
- A `rowAnimator` is not handed a row there. The row stands further from the
  viewport than the animator may displace one, and it is handed over once it
  comes within that distance, at rest, as a row mounted on arrival is.
- While the width changes the range is dropped: every mounted row is laid out
  again on each step of a resize, and rows kept past the viewport would
  multiply exactly that. It comes back once the width has held still.

### The scroller

A list whose content outgrows its viewport draws an overlay scroller. Hosts
that would rather it did not say so with one sentence on either platform:

```swift
list.showsVerticalScrollIndicator = false
```

UIKit inherits the property from `UIScrollView`; the AppKit list declares its
own, which also keeps the scroller's geometry pass from running at all. Either
way this hides the report, not the range: everything still scrolls exactly as
far as it did.

### Subclassing

`ListView`, `ListScrollView` and `ListRowView` are all `open`, and so is the
row lifecycle: a subclass can step into mounting (`mountRowView(at:)`),
filling in (`configureRowView(_:with:at:registrationIndex:)`,
`reconfigureRow(with:)`), recycling (`recycleRow(with:)`) and the reuse pool
(`makeRowView(forRegistrationAt:)`, `dequeueReusableRowView(forRegistrationAt:)`,
`enqueueReusableRowView(_:forRegistrationAt:)`), as well as the content
calls, `layoutContent()` and the scroll calls.

```swift
final class ChatList: ListView<Message> {
    var streamingID: Message.ID?

    /// Keeps the streaming answer's row out of the pool while it is
    /// scrolled away.
    override func recycleRow(with identifier: Message.ID) -> ListRowView? {
        if identifier == streamingID { return nil }
        return super.recycleRow(with: identifier)
    }
}
```

Overrides must call `super` unless the member's documentation says
otherwise. What stays closed is storage the list keeps consistent across those
calls, and the work and reads done on every layout pass — the pass's own
mounting, placing and recycling loops, `contentOffset`, `contentSize`,
`rectForRow(at:)`, `placedFrame`, `topInset` — where an overridable member
would cost dynamic dispatch on the hottest path.

## Migrating from 2.x

| 2.x | 3.0 |
| --- | --- |
| `ListView` + `ListViewDiffableDataSource` + adapter | `ListView<Item>` |
| `ListViewAdapter` / `ListViewTypedAdapter` | `list.rows { ListRow(…) }` |
| `ListViewDataSourceSnapshot` | your own `[Item]` |
| `dataSource.applySnapshot(_:animatingDifferences:)` | `list.apply(_:animated:)` |
| `dataSource.updateItem(_:)` | `list.update(_:)` |
| appending via a snapshot | `list.append(_:)` |
| `listView.rowView(at:)` | `list.rowView(for: id)` |
| `invalidateLayout(forRowWithID:)` | `invalidateLayout(forRowWith:)` |
| `ScrollPosition.none` | `ListRowPosition.nearest` |
| `deferredSizeCalculation` | removed; slicing is the only model |
| `hasVerticalScroller` / `autohidesScrollers` | removed; the scroller appears when the content overflows and autohides per the system preference |
| `AnimationBlockView` | removed; add the list as a subview directly |

The row-kind type is gone. Where you switched on a kind, register one
`ListRow` per row type and select with `when`.

## Tests

```bash
swift test
```

## Benchmarks

```bash
swift run -c release ListViewKitBenchmarks
```

`LVK_ITEMS` and `LVK_BENCH` narrow a run to one size or one path. See
[`Benchmarks/README.md`](./Benchmarks/README.md).

Measured on an Apple Silicon Mac, Release, 800×600 viewport, 100,000 rows:

| | 2.x | 3.0 |
| --- | ---: | ---: |
| Initial layout | 362 ms | 42 ms |
| 20k visible-range queries | 11.8 ms | 3.0 ms |
| 20k content-offset writes | 503 ms | 21 ms |
| 1k tail item updates | 33.7 ms | 9.7 ms |
| Appending one row | 225 ms | 0.03 ms |
| Width reflow | 152 ms | 4.9 ms |

## Examples

- `Example/ListExample`: UIKit.
- `Example/ListExampleMac`: AppKit, as a Swift package.

## License

ListViewKit is available under the MIT License. See [LICENSE](./LICENSE).

---

Copyright 2025 © Lakr233 & FlowDown Team. All rights reserved.
