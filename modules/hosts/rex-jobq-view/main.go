// rex-jobq-view: the ⌃⌘J pane. Live rex-job board for worker-bee; click a job (or ↑/↓ then Enter)
// to open its log in the "jobs" Rex session.
//
// Usage: rex-jobq-view BOARD_PY OPENER
//
// Every 5 s it pipes BOARD_PY (rex-jobq-board.py) to python3 on worker-bee over ssh. The board
// ends with "\x1e" + JSON [[line, label, log], ...]; activating a job runs OPENER LABEL LOG
// (errors go to ~/Library/Logs/rex-jobq-open.log).
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	tea "github.com/charmbracelet/bubbletea"
)

const hint = "click a job, or ↑/↓ + Enter, to open its log (Rex session 'jobs')"

var (
	board, opener string
	sgr           = regexp.MustCompile(`\x1b\[[0-9;]*m`)
	home, _       = os.UserHomeDir()
)

type job struct{ label, log string }

type boardMsg struct {
	lines  []string
	jobs   map[int]job
	cached time.Time // non-zero: shown from the local cache while the first fetch runs
}

type tickMsg struct{}
type clearMsg struct{ at time.Time }

type model struct {
	w, h   int
	lines  []string
	jobs   map[int]job
	sel    string // selected job label
	hover  string
	msg    string
	msgAt  time.Time
	loaded bool
	cached time.Time
}

// The last good board is cached locally so a new pane shows it at once instead of waiting
// for ssh + the board script.
var cachePath = filepath.Join(home, ".cache", "rex-jobq", "last.out")

func parse(out string) (boardMsg, error) {
	text, meta, _ := strings.Cut(out, "\x1e")
	var rows [][]any
	if meta != "" {
		if err := json.Unmarshal([]byte(meta), &rows); err != nil {
			return boardMsg{}, err
		}
	}
	jobs := map[int]job{}
	for _, r := range rows {
		if len(r) == 3 {
			i, _ := r[0].(float64)
			l, _ := r[1].(string)
			g, _ := r[2].(string)
			jobs[int(i)] = job{l, g}
		}
	}
	return boardMsg{lines: strings.Split(strings.TrimRight(text, "\n"), "\n"), jobs: jobs}, nil
}

func loadCache() tea.Msg {
	st, err := os.Stat(cachePath)
	if err != nil {
		return nil
	}
	b, err := os.ReadFile(cachePath)
	if err != nil {
		return nil
	}
	msg, err := parse(string(b))
	if err != nil {
		return nil
	}
	msg.cached = st.ModTime()
	return msg
}

func sshArgs(cmd string) []string {
	return []string{"-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "ControlMaster=auto",
		"-o", "ControlPath=" + filepath.Join(home, ".ssh", "cm-jobq-%C"), "-o", "ControlPersist=60",
		"worker-bee", cmd}
}

func vmStatus() string {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	c := exec.CommandContext(ctx, "gcloud", "compute", "instances", "describe", "worker-bee",
		"--zone", "europe-west1-d", "--project", "king-antoine-test-sandbox", "--format=value(status)")
	c.Env = append(os.Environ(), "PATH="+os.Getenv("PATH")+":"+filepath.Join(home, ".nix-profile", "bin"))
	out, err := c.Output()
	if s := strings.TrimSpace(string(out)); err == nil && s != "" {
		return s
	}
	return "off VPN?"
}

func fetch(w, h int) tea.Cmd {
	return func() tea.Msg {
		if w <= 0 {
			w, h = 80, 40
		}
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		f, err := os.Open(board)
		var out, errb bytes.Buffer
		if err == nil {
			defer f.Close()
			c := exec.CommandContext(ctx, "/usr/bin/ssh", sshArgs(fmt.Sprintf("python3 - %d %d", w-1, h-1))...)
			c.Env = append(os.Environ(), "WB_NO_WAKE=1")
			c.Stdin, c.Stdout, c.Stderr = f, &out, &errb
			err = c.Run()
		}
		if err == nil && out.Len() == 0 {
			err = fmt.Errorf("empty board")
		}
		if err == nil {
			var msg boardMsg
			if msg, err = parse(out.String()); err == nil {
				os.MkdirAll(filepath.Dir(cachePath), 0o755)
				if os.WriteFile(cachePath+".tmp", out.Bytes(), 0o644) == nil {
					os.Rename(cachePath+".tmp", cachePath)
				}
				return msg
			}
		}
		e := strings.TrimSpace(errb.String())
		if e == "" {
			e = err.Error()
		}
		if len(e) > 200 {
			e = e[:200]
		}
		return boardMsg{lines: []string{
			fmt.Sprintf("worker-bee unreachable (%s): %s", time.Now().Format("15:04:05"), vmStatus()),
			"💤 if SUSPENDED: any ssh to worker-bee, rex-job or wb-awake wakes it. Dashboards don't.",
			"\x1b[2m" + e + "\x1b[0m"}, jobs: map[int]job{}}
	}
}

func tick() tea.Cmd { return tea.Tick(5*time.Second, func(time.Time) tea.Msg { return tickMsg{} }) }

func (m model) Init() tea.Cmd { return loadCache } // first fetch waits for the window size

func (m model) labels() []string {
	var out []string
	seen := map[string]bool{}
	for i := range m.lines {
		if j, ok := m.jobs[i]; ok && !seen[j.label] {
			seen[j.label] = true
			out = append(out, j.label)
		}
	}
	return out
}

func (m *model) open(label string) tea.Cmd {
	var log string
	for _, j := range m.jobs {
		if j.label == label {
			log = j.log
			break
		}
	}
	m.sel, m.msg, m.msgAt = label, "opening "+label+" …", time.Now()
	if log != "" {
		lf, _ := os.OpenFile(filepath.Join(home, "Library", "Logs", "rex-jobq-open.log"),
			os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o644)
		c := exec.Command(opener, label, log)
		c.Stdout, c.Stderr = lf, lf
		if c.Start() == nil {
			go func() { c.Wait(); lf.Close() }()
		}
	}
	at := m.msgAt
	return tea.Tick(4*time.Second, func(time.Time) tea.Msg { return clearMsg{at} })
}

func (m model) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch msg := msg.(type) {
	case tea.WindowSizeMsg:
		first := m.w == 0
		m.w, m.h = msg.Width, msg.Height
		if first {
			return m, fetch(m.w, m.h)
		}
	case boardMsg:
		if !msg.cached.IsZero() {
			if !m.loaded {
				m.lines, m.jobs, m.loaded, m.cached = msg.lines, msg.jobs, true, msg.cached
			}
			return m, nil
		}
		m.lines, m.jobs, m.loaded, m.cached = msg.lines, msg.jobs, true, time.Time{}
		return m, tick()
	case tickMsg:
		return m, fetch(m.w, m.h)
	case clearMsg:
		if msg.at.Equal(m.msgAt) {
			m.msg = ""
		}
	case tea.MouseMsg:
		j, ok := m.jobs[msg.Y]
		switch {
		case msg.Action == tea.MouseActionMotion:
			m.hover = ""
			if ok {
				m.hover = j.label
			}
		case msg.Action == tea.MouseActionPress && msg.Button == tea.MouseButtonLeft && ok:
			return m, m.open(j.label)
		}
	case tea.KeyMsg:
		labs := m.labels()
		cur := -1
		for i, l := range labs {
			if l == m.sel {
				cur = i
			}
		}
		switch msg.String() {
		case "q", "ctrl+c":
			return m, tea.Quit
		case "up", "k":
			if len(labs) > 0 {
				if cur < 0 {
					cur = len(labs)
				}
				m.sel = labs[max(0, cur-1)]
			}
		case "down", "j":
			if len(labs) > 0 {
				m.sel = labs[min(len(labs)-1, cur+1)]
			}
		case "enter":
			if cur >= 0 {
				return m, m.open(m.sel)
			}
		case "esc":
			m.sel = ""
		}
	}
	return m, nil
}

func (m model) View() string {
	if !m.loaded {
		return "loading worker-bee jobs…"
	}
	h := max(1, m.h-1)
	var b strings.Builder
	for i, line := range m.lines {
		if i >= h {
			break
		}
		if j, ok := m.jobs[i]; ok && (j.label == m.sel || j.label == m.hover) {
			plain := []rune(sgr.ReplaceAllString(line, ""))
			if len(plain) < m.w {
				plain = append(plain, []rune(strings.Repeat(" ", m.w-len(plain)))...)
			}
			style := "\x1b[48;5;238m" // hover
			if j.label == m.sel {
				style = "\x1b[7m"
			}
			line = style + string(plain) + "\x1b[0m"
		}
		b.WriteString(line + "\x1b[0m\n")
	}
	for i := len(m.lines); i < h; i++ {
		b.WriteString("\n")
	}
	foot := hint
	if m.msg != "" {
		foot = m.msg
	} else if !m.cached.IsZero() {
		foot = fmt.Sprintf("cached from %s ago, refreshing…", time.Since(m.cached).Round(time.Second))
	}
	if r := []rune(foot); len(r) > m.w && m.w > 0 {
		foot = string(r[:m.w])
	}
	b.WriteString("\x1b[2m" + foot + "\x1b[0m")
	return b.String()
}

func main() {
	if len(os.Args) != 3 {
		fmt.Fprintln(os.Stderr, "usage: rex-jobq-view BOARD_PY OPENER")
		os.Exit(2)
	}
	board, opener = os.Args[1], os.Args[2]
	p := tea.NewProgram(model{}, tea.WithAltScreen(), tea.WithMouseAllMotion())
	if _, err := p.Run(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
