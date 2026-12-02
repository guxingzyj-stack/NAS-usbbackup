package main

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"slices"
	"strconv"
	"sync"
	"syscall"
	"time"
)

const (
	apiPrefix  = "/usbbackup-api/"
	pollPeriod = 3 * time.Second
	maxHistory = 30
)

var errDetached = errors.New("USB 分区已卸载或移除")

type settings struct {
	Enabled bool   `json:"enabled"`
	Volume  string `json:"volume"`
}

type job struct {
	ID        string `json:"id"`
	Kind      string `json:"kind"`
	Device    string `json:"device"`
	Label     string `json:"label"`
	Phase     string `json:"phase"`
	State     string `json:"state"`
	Volume    string `json:"volume"`
	Message   string `json:"message,omitempty"`
	UnplugTip string `json:"unplug_tip,omitempty"`
	Started   int64  `json:"started_at"`
	Updated   int64  `json:"updated_at"`
	Finished  int64  `json:"finished_at,omitempty"`
	Total     int64  `json:"total_bytes"`
	Copied    int64  `json:"copied_bytes"`
	Speed     int64  `json:"speed_bps"`
}

type monitor struct {
	platform storagePlatform
	rules    fileRules
	data     string

	mu         sync.Mutex
	config     settings
	generation uint64
	active     *job
	history    []job
	notice     string
}

func readJSON(path string, value any) error {
	file, err := os.Open(path)
	if err != nil {
		return err
	}
	defer file.Close()
	return json.NewDecoder(file).Decode(value)
}

func saveJSON(data, name string, value any) error {
	file, err := os.CreateTemp(data, ".usbbackup-")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	if err := json.NewEncoder(file).Encode(value); err != nil {
		file.Close()
		return err
	}
	if err := file.Sync(); err != nil {
		file.Close()
		return err
	}
	if err := file.Close(); err != nil {
		return err
	}
	return os.Rename(file.Name(), filepath.Join(data, name))
}

func newMonitor(platform storagePlatform, data string, rules fileRules) (*monitor, error) {
	m := &monitor{platform: platform, rules: rules, data: data, config: settings{Enabled: true}, history: []job{}}
	if err := readJSON(filepath.Join(data, "settings.json"), &m.config); err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, fmt.Errorf("读取备份设置：%w", err)
	}
	if err := readJSON(filepath.Join(data, "history.json"), &m.history); err != nil && !errors.Is(err, os.ErrNotExist) {
		log.Printf("读取备份历史：%v", err)
		m.history = []job{}
	}
	if len(m.history) > maxHistory {
		m.history = m.history[:maxHistory]
	}
	return m, nil
}

func (m *monitor) updateSettings(update func(*settings)) (settings, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	next := m.config
	update(&next)
	if next != m.config {
		if err := saveJSON(m.data, "settings.json", next); err != nil {
			return m.config, err
		}
		m.config = next
		m.generation++
	}
	return m.config, nil
}

func (m *monitor) configuration() (settings, uint64) {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.config, m.generation
}

func (m *monitor) setNotice(message string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.notice != message && message != "" {
		log.Print(message)
	}
	m.notice = message
}

func findTarget(targets []target, id string) (target, bool) {
	i := slices.IndexFunc(targets, func(t target) bool { return t.ID == id })
	if i < 0 {
		return target{}, false
	}
	return targets[i], true
}

func (m *monitor) backup(ctx context.Context, device source, dest target, generation uint64) bool {
	m.mu.Lock()
	if ctx.Err() != nil || generation != m.generation {
		m.mu.Unlock()
		return false
	}
	now := time.Now().Unix()
	current := job{ID: rand.Text(), Kind: "usb", Device: device.key, Label: device.label, Phase: "mounting",
		State: "running", Volume: dest.ID, Started: now, Updated: now}
	m.active = &current
	m.mu.Unlock()

	var lastCheck time.Time
	check := func(force bool) error {
		if err := ctx.Err(); err != nil {
			return err
		}
		if !force && time.Since(lastCheck) < pollPeriod {
			return nil
		}
		sources, err := m.platform.sources(ctx)
		if err != nil {
			return err
		}
		if !slices.Contains(sources, device) {
			return errDetached
		}
		targets, err := m.platform.targets(ctx)
		if err != nil {
			return err
		}
		if !slices.Contains(targets, dest) {
			return errors.New("备份目标已卸载或写入授权已撤销")
		}
		lastCheck = time.Now()
		return nil
	}
	report := func(phase string, copied, total, speed int64) {
		m.mu.Lock()
		defer m.mu.Unlock()
		current.Phase, current.Copied, current.Total, current.Speed = phase, copied, total, speed
		current.Updated = time.Now().Unix()
	}
	changed, err := copyPartition(ctx, device, dest, m.rules, check, report)
	if err != nil && !errors.Is(err, errDetached) && ctx.Err() == nil {
		if checkErr := check(true); errors.Is(checkErr, errDetached) {
			err = checkErr
		}
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	current.Finished = time.Now().Unix()
	current.Updated, current.Speed = current.Finished, 0
	switch {
	case err != nil:
		current.State, current.Message = "failed", err.Error()
		if errors.Is(err, errDetached) || ctx.Err() != nil {
			current.State = "interrupted"
		}
	case changed:
		current.State = "succeeded"
	default:
		current.State = "no_changes"
	}
	if err == nil {
		current.UnplugTip = "请在绿联中安全弹出后再拔出设备"
	}
	m.active = nil
	m.history = append([]job{current}, m.history...)
	if len(m.history) > maxHistory {
		m.history = m.history[:maxHistory]
	}
	if err := saveJSON(m.data, "history.json", m.history); err != nil {
		log.Printf("保存备份历史：%v", err)
	}
	return true
}

func (m *monitor) watch(ctx context.Context) {
	ticker := time.NewTicker(pollPeriod)
	defer ticker.Stop()
	seen := make(map[string]source)
	var lastGeneration uint64
	for {
		config, generation := m.configuration()
		if generation != lastGeneration {
			clear(seen)
			lastGeneration = generation
		}
		m.poll(ctx, config, generation, seen)
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

func (m *monitor) poll(ctx context.Context, config settings, generation uint64, seen map[string]source) {
	if !config.Enabled {
		m.setNotice("自动备份已关闭")
		return
	}
	if config.Volume == "" {
		m.setNotice("请先选择备份目标")
		return
	}
	sources, err := m.platform.sources(ctx)
	if err != nil {
		m.setNotice("暂时无法读取 USB 设备：" + err.Error())
		return
	}
	for key, previous := range seen {
		if !slices.Contains(sources, previous) {
			delete(seen, key)
		}
	}
	for _, device := range sources {
		if _, ok := seen[device.key]; ok {
			continue
		}
		targets, err := m.platform.targets(ctx)
		if err != nil {
			m.setNotice("暂时无法读取备份目标：" + err.Error())
			return
		}
		dest, ok := findTarget(targets, config.Volume)
		if !ok {
			m.setNotice("所选共享目录不可用，请检查授权和存储空间")
			return
		}
		m.setNotice("")
		if m.backup(ctx, device, dest, generation) {
			seen[device.key] = device
		}
		// Refresh the external list before starting another partition.
		return
	}
	m.setNotice("")
}

func reply(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	if err := json.NewEncoder(w).Encode(body); err != nil {
		log.Printf("输出 API 响应：%v", err)
	}
}

func problem(w http.ResponseWriter, status int, message string) {
	reply(w, status, map[string]string{"error": message})
}

func decodeSetting(w http.ResponseWriter, r *http.Request, action string, value any) bool {
	if r.Header.Get("X-USBBackup-Action") != action {
		problem(w, http.StatusForbidden, "设置操作未授权")
		return false
	}
	decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, 2048))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(value); err != nil || decoder.Decode(new(any)) != io.EOF {
		problem(w, http.StatusBadRequest, "设置格式错误")
		return false
	}
	return true
}

func (m *monitor) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path == "/" && (r.Method == http.MethodGet || r.Method == http.MethodHead) {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	roles, ids := r.Header.Values("Ugreen-User-Type"), r.Header.Values("Ugreen-User-Id")
	if len(roles) != 1 || roles[0] != "admin" || len(ids) != 1 {
		problem(w, http.StatusForbidden, "请重新登录绿联管理员账号")
		return
	}
	if id, err := strconv.ParseUint(ids[0], 10, 64); err != nil || id == 0 {
		problem(w, http.StatusForbidden, "请重新登录绿联管理员账号")
		return
	}
	switch r.URL.Path {
	case apiPrefix + "status":
		if r.Method != http.MethodGet {
			problem(w, http.StatusMethodNotAllowed, "请求方法不支持")
			return
		}
		m.mu.Lock()
		active := []job{}
		if m.active != nil {
			active = append(active, *m.active)
		}
		history, notice := append([]job{}, m.history...), m.notice
		m.mu.Unlock()
		reply(w, http.StatusOK, map[string]any{"available": true, "active": active, "history": history,
			"now": time.Now().Unix(), "notice": notice})
	case apiPrefix + "target":
		m.handleTarget(w, r)
	case apiPrefix + "automatic":
		m.handleAutomatic(w, r)
	default:
		problem(w, http.StatusNotFound, "接口不存在")
	}
}

func (m *monitor) handleTarget(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodPost {
		problem(w, http.StatusMethodNotAllowed, "请求方法不支持")
		return
	}
	var request struct {
		Volume string `json:"volume"`
	}
	if r.Method == http.MethodPost && !decodeSetting(w, r, "set-volume", &request) {
		return
	}
	targets, err := m.platform.targets(r.Context())
	if err != nil {
		log.Print(err)
		problem(w, http.StatusServiceUnavailable, "暂时无法读取绿联共享目录")
		return
	}
	config, _ := m.configuration()
	if r.Method == http.MethodPost {
		if _, ok := findTarget(targets, request.Volume); !ok {
			problem(w, http.StatusBadRequest, "请选择已授权可写的内部共享目录")
			return
		}
		config, err = m.updateSettings(func(next *settings) { next.Volume = request.Volume })
		if err != nil {
			log.Print(err)
			problem(w, http.StatusInternalServerError, "保存备份目标失败")
			return
		}
	}
	type choice struct {
		Path string  `json:"path"`
		Free *uint64 `json:"free_bytes,omitempty"`
	}
	choices := make([]choice, 0, len(targets))
	for _, t := range targets {
		item := choice{Path: t.ID}
		if root, err := os.OpenRoot(t.Path); err == nil {
			if free, err := freeBytes(root); err == nil {
				item.Free = &free
			}
			root.Close()
		}
		choices = append(choices, item)
	}
	selected, _ := findTarget(targets, config.Volume)
	reply(w, http.StatusOK, map[string]any{"selected": config.Volume, "resolved": selected.ID,
		"requires_selection": true, "choices": choices})
}

func (m *monitor) handleAutomatic(w http.ResponseWriter, r *http.Request) {
	config, _ := m.configuration()
	switch r.Method {
	case http.MethodGet:
	case http.MethodPost:
		var request struct {
			Enabled *bool `json:"enabled"`
		}
		if !decodeSetting(w, r, "set-automatic", &request) {
			return
		}
		if request.Enabled == nil {
			problem(w, http.StatusBadRequest, "请选择开启或关闭")
			return
		}
		var err error
		config, err = m.updateSettings(func(next *settings) { next.Enabled = *request.Enabled })
		if err != nil {
			log.Print(err)
			problem(w, http.StatusInternalServerError, "保存自动备份状态失败")
			return
		}
	default:
		problem(w, http.StatusMethodNotAllowed, "请求方法不支持")
		return
	}
	reply(w, http.StatusOK, map[string]bool{"enabled": config.Enabled})
}

func run() error {
	port := flag.Int("port", 21946, "local UGOS reverse-proxy port")
	flag.Parse()
	install, data := os.Getenv("UGAPP_INSTALL_DIR"), os.Getenv("UGAPP_DATA_DIR")
	if !filepath.IsAbs(install) || !filepath.IsAbs(data) {
		return errors.New("UGAPP_INSTALL_DIR 和 UGAPP_DATA_DIR 必须由 UGOS 提供")
	}
	var rules fileRules
	if err := readJSON(filepath.Join(install, "media.json"), &rules); err != nil {
		return err
	}
	m, err := newMonitor(newPlatform(ugosSocket, install), data, rules)
	if err != nil {
		return err
	}
	listener, err := net.Listen("tcp4", net.JoinHostPort("127.0.0.1", strconv.Itoa(*port)))
	if err != nil {
		return err
	}
	server := &http.Server{Handler: m, ReadHeaderTimeout: 4 * time.Second, ReadTimeout: 10 * time.Second,
		WriteTimeout: 15 * time.Second, IdleTimeout: 30 * time.Second}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer stop()
	done := make(chan struct{})
	go func() {
		defer close(done)
		m.watch(ctx)
	}()
	go func() {
		<-ctx.Done()
		shutdown, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		if err := server.Shutdown(shutdown); err != nil {
			log.Print(err)
		}
	}()
	err = server.Serve(listener)
	stop()
	<-done
	if errors.Is(err, http.ErrServerClosed) {
		return nil
	}
	return err
}

func main() {
	if err := run(); err != nil {
		log.Fatal(err)
	}
}
