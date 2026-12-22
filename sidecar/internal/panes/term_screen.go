package panes

func (t *term) setAlt(on bool, mode int) {
	if on == t.alt {
		if on && mode != 47 {
			for i := range t.lines {
				t.lines[i] = t.blankLine(attr{})
			}
		}
		return
	}
	if on {
		if mode == 1049 {
			t.saveCursor(&t.altCursor)
		}
		t.mainLines = t.lines
		t.lines = make([]line, t.rows)
		for i := range t.lines {
			t.lines[i] = t.blankLine(attr{})
		}
		t.alt = true
		return
	}
	t.lines = t.mainLines
	t.mainLines = nil
	t.alt = false
	t.fitLines()
	if mode == 1049 {
		t.restoreCursor(&t.altCursor)
	}
}

// fitLines makes the visible lines match the current size (after a resize
// while the other screen was up).
func (t *term) fitLines() {
	for len(t.lines) < t.rows {
		t.lines = append(t.lines, t.blankLine(attr{}))
	}
	if len(t.lines) > t.rows {
		t.lines = t.lines[:t.rows]
	}
	for i := range t.lines {
		t.lines[i] = t.fitLine(t.lines[i])
	}
}

func (t *term) fitLine(l line) line {
	if len(l.cells) == t.cols {
		return l
	}
	if len(l.cells) > t.cols {
		l.cells = l.cells[:t.cols:t.cols]
		if t.cols > 0 && l.cells[t.cols-1].w == 2 {
			l.cells[t.cols-1] = blankCell(attr{})
		}
		return l
	}
	n := make([]cell, t.cols)
	copy(n, l.cells)
	for i := len(l.cells); i < t.cols; i++ {
		n[i] = blankCell(attr{})
	}
	l.cells = n
	return l
}

func (t *term) saveCursor(s *savedCursor) {
	*s = savedCursor{x: t.cx, y: t.cy, pen: t.pen, origin: t.origin, charsets: t.charsets, gl: t.gl, wrapNext: t.wrapNext, set: true}
}

func (t *term) restoreCursor(s *savedCursor) {
	if !s.set {
		t.cx, t.cy, t.wrapNext = 0, 0, false
		t.pen, t.origin = attr{}, false
		return
	}
	t.cx, t.cy, t.pen, t.origin, t.charsets, t.gl, t.wrapNext = s.x, s.y, s.pen, s.origin, s.charsets, s.gl, s.wrapNext
	t.clampCursor()
}

func (t *term) clampCursor() {
	if t.cx >= t.cols {
		t.cx = t.cols - 1
	}
	if t.cy >= t.rows {
		t.cy = t.rows - 1
	}
	if t.cx < 0 {
		t.cx = 0
	}
	if t.cy < 0 {
		t.cy = 0
	}
}

func (t *term) cursorReport() (x, y int) {
	y = t.cy + 1
	if t.origin {
		y -= t.top
	}
	return t.cx + 1, y
}

func (t *term) moveTo(x, y int) {
	t.cx, t.cy, t.wrapNext = x, y, false
	t.clampCursor()
}

func (t *term) cup(row, col int) {
	if t.origin {
		row += t.top
		if row > t.bot {
			row = t.bot
		}
	}
	t.moveTo(col, row)
}

func (t *term) clampUp(y int) int {
	if t.cy >= t.top && y < t.top {
		return t.top
	}
	return y
}

func (t *term) clampDown(y int) int {
	if t.cy <= t.bot && y > t.bot {
		return t.bot
	}
	return y
}

func (t *term) tab(n int) {
	t.wrapNext = false
	for n > 0 {
		x := t.cx + 1
		for x < t.cols-1 && !t.tabs[x] {
			x++
		}
		if x >= t.cols {
			x = t.cols - 1
		}
		t.cx = x
		n--
	}
	for n < 0 {
		x := t.cx - 1
		for x > 0 && !t.tabs[x] {
			x--
		}
		if x < 0 {
			x = 0
		}
		t.cx = x
		n++
	}
}

func (t *term) lineFeed() {
	t.wrapNext = false
	if t.cy == t.bot {
		t.scrollUp(t.top, t.bot, 1)
	} else if t.cy < t.rows-1 {
		t.cy++
	}
}

func (t *term) reverseIndex() {
	t.wrapNext = false
	if t.cy == t.top {
		t.scrollDown(t.top, t.bot, 1)
	} else if t.cy > 0 {
		t.cy--
	}
}

func (t *term) pushHistory(l line) {
	if t.histMax <= 0 {
		return
	}
	// Keep only the written part: most lines are much shorter than the
	// screen, and history is 10 000 of them.
	n := len(l.cells)
	for n > 0 && l.cells[n-1].r == 0 && l.cells[n-1].w == 1 && l.cells[n-1].a == (attr{}) {
		n--
	}
	c := make([]cell, n)
	copy(c, l.cells[:n])
	t.history = append(t.history, line{cells: c, wrapped: l.wrapped})
	if len(t.history) > t.histMax+t.histMax/8+16 {
		keep := make([]line, t.histMax)
		copy(keep, t.history[len(t.history)-t.histMax:])
		t.history = keep
	}
}

// trimHistory enforces the exact limit (capture reads it).
func (t *term) hist() []line {
	if len(t.history) > t.histMax {
		return t.history[len(t.history)-t.histMax:]
	}
	return t.history
}

func (t *term) scrollUp(top, bot, n int) {
	if n <= 0 {
		return
	}
	if n > bot-top+1 {
		n = bot - top + 1
	}
	if top == 0 && !t.alt {
		for i := 0; i < n; i++ {
			t.pushHistory(t.lines[i])
		}
	}
	copy(t.lines[top:bot+1], t.lines[top+n:bot+1])
	for y := bot - n + 1; y <= bot; y++ {
		t.lines[y] = t.blankLine(t.pen)
	}
}

func (t *term) scrollDown(top, bot, n int) {
	if n <= 0 {
		return
	}
	if n > bot-top+1 {
		n = bot - top + 1
	}
	copy(t.lines[top+n:bot+1], t.lines[top:bot+1-n])
	for y := top; y < top+n; y++ {
		t.lines[y] = t.blankLine(t.pen)
	}
}

func (t *term) insertLines(n int) {
	if t.cy < t.top || t.cy > t.bot {
		return
	}
	t.scrollDown(t.cy, t.bot, n)
	t.cx, t.wrapNext = 0, false
}

func (t *term) deleteLines(n int) {
	if t.cy < t.top || t.cy > t.bot {
		return
	}
	if n > t.bot-t.cy+1 {
		n = t.bot - t.cy + 1
	}
	copy(t.lines[t.cy:t.bot+1], t.lines[t.cy+n:t.bot+1])
	for y := t.bot - n + 1; y <= t.bot; y++ {
		t.lines[y] = t.blankLine(t.pen)
	}
	t.cx, t.wrapNext = 0, false
}

// clearCells blanks [x0, x1) of row y, fixing up wide chars cut in half.
func (t *term) clearCells(y, x0, x1 int) {
	l := t.lines[y].cells
	if x0 < 0 {
		x0 = 0
	}
	if x1 > len(l) {
		x1 = len(l)
	}
	if x0 >= x1 {
		return
	}
	if x0 > 0 && l[x0].w == 0 {
		l[x0-1] = blankCell(t.pen)
	}
	if x1 < len(l) && l[x1].w == 0 {
		l[x1] = blankCell(t.pen)
	}
	for x := x0; x < x1; x++ {
		l[x] = blankCell(t.pen)
	}
}

func (t *term) eraseLine(mode int) {
	switch mode {
	case 0:
		t.clearCells(t.cy, t.cx, t.cols)
		t.lines[t.cy].wrapped = false
	case 1:
		t.clearCells(t.cy, 0, t.cx+1)
	case 2:
		t.clearCells(t.cy, 0, t.cols)
		t.lines[t.cy].wrapped = false
	}
}

func (t *term) eraseDisplay(mode int) {
	switch mode {
	case 0:
		t.eraseLine(0)
		for y := t.cy + 1; y < t.rows; y++ {
			t.lines[y] = t.blankLine(t.pen)
		}
	case 1:
		for y := 0; y < t.cy; y++ {
			t.lines[y] = t.blankLine(t.pen)
		}
		t.clearCells(t.cy, 0, t.cx+1)
	case 2:
		// tmux's scroll-on-clear (default on): a whole-screen clear of the
		// main screen first scrolls what was on it into history.
		if !t.alt {
			last := -1
			for y := t.rows - 1; y >= 0; y-- {
				if !lineEmpty(t.lines[y]) {
					last = y
					break
				}
			}
			for y := 0; y <= last; y++ {
				t.pushHistory(t.lines[y])
			}
		}
		for y := 0; y < t.rows; y++ {
			t.lines[y] = t.blankLine(t.pen)
		}
	case 3:
		t.history = nil
	}
}

func lineEmpty(l line) bool {
	for _, c := range l.cells {
		if c.r != 0 || c.a.bg != 0 {
			return false
		}
	}
	return true
}

func (t *term) eraseChars(n int) {
	t.clearCells(t.cy, t.cx, t.cx+n)
}

func (t *term) insertChars(n int) {
	l := t.lines[t.cy].cells
	if t.cx >= len(l) {
		return
	}
	if n > len(l)-t.cx {
		n = len(l) - t.cx
	}
	copy(l[t.cx+n:], l[t.cx:len(l)-n])
	for x := t.cx; x < t.cx+n; x++ {
		l[x] = blankCell(t.pen)
	}
	if l[len(l)-1].w == 2 {
		l[len(l)-1] = blankCell(t.pen)
	}
	if t.cx+n < len(l) && l[t.cx+n].w == 0 {
		l[t.cx+n] = blankCell(t.pen)
	}
	t.wrapNext = false
}

func (t *term) deleteChars(n int) {
	l := t.lines[t.cy].cells
	if t.cx >= len(l) {
		return
	}
	if n > len(l)-t.cx {
		n = len(l) - t.cx
	}
	if t.cx > 0 && l[t.cx].w == 0 {
		l[t.cx-1] = blankCell(t.pen)
	}
	copy(l[t.cx:], l[t.cx+n:])
	for x := len(l) - n; x < len(l); x++ {
		l[x] = blankCell(t.pen)
	}
	if l[t.cx].w == 0 {
		l[t.cx] = blankCell(t.pen)
	}
	t.wrapNext = false
}
