package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"
)

const ugosSocket = "/run/ugreen.pub/ugreen_openapi.sock"

var partitionKey = regexp.MustCompile("^[a-zA-Z0-9_][a-zA-Z0-9._-]{0,127}$")

type source struct {
	key   string
	label string
	path  string
}

type target struct {
	ID   string `json:"nas_path"`
	Path string `json:"path"`
}

type storagePlatform interface {
	sources(context.Context) ([]source, error)
	targets(context.Context) ([]target, error)
}

type ugosPlatform struct {
	client  *http.Client
	install string
}

func newPlatform(socket, install string) ugosPlatform {
	dialer := &net.Dialer{}
	transport := &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		return dialer.DialContext(ctx, "unix", socket)
	}}
	return ugosPlatform{client: &http.Client{Transport: transport, Timeout: 4 * time.Second}, install: install}
}

func (p ugosPlatform) get(ctx context.Context, route string, data any) error {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, "http://localhost/v1/storage/"+route, nil)
	if err != nil {
		return err
	}
	response, err := p.client.Do(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return fmt.Errorf("绿联存储接口 %s 返回 HTTP %d", route, response.StatusCode)
	}
	result := struct {
		Code *int            `json:"code"`
		Data json.RawMessage `json:"data"`
	}{}
	if err := json.NewDecoder(io.LimitReader(response.Body, 1<<20)).Decode(&result); err != nil {
		return err
	}
	if result.Code == nil || *result.Code != 0 || len(result.Data) == 0 || string(result.Data) == "null" {
		return fmt.Errorf("绿联存储接口 %s 返回异常", route)
	}
	return json.Unmarshal(result.Data, data)
}

func (p ugosPlatform) sources(ctx context.Context) ([]source, error) {
	data := struct {
		Disks []struct {
			Model      string   `json:"model"`
			MountPaths []string `json:"mount_paths"`
			Partitions []struct {
				Label string `json:"label"`
				Path  string `json:"mount_path"`
			} `json:"partitions"`
		} `json:"disks"`
	}{}
	if err := p.get(ctx, "external/disks", &data); err != nil {
		return nil, err
	}
	var result []source
	seen := make(map[string]bool)
	for _, disk := range data.Disks {
		labels := make(map[string]string)
		for _, part := range disk.Partitions {
			labels[part.Path] = part.Label
		}
		for _, relative := range disk.MountPaths {
			key, ok := strings.CutPrefix(relative, "shared/usbs/")
			if !ok || !partitionKey.MatchString(key) || seen[key] {
				continue
			}
			label := labels[relative]
			if label == "" {
				label = disk.Model
			}
			result = append(result, source{key: key, label: label, path: filepath.Join(p.install, relative)})
			seen[key] = true
		}
	}
	return result, nil
}

func (p ugosPlatform) targets(ctx context.Context) ([]target, error) {
	data := struct {
		Directories []struct {
			target
			Permission string `json:"permission"`
			Source     string `json:"source"`
		} `json:"directories"`
	}{}
	if err := p.get(ctx, "shared-directories", &data); err != nil {
		return nil, err
	}
	var result []target
	seen := make(map[string]bool)
	for _, dir := range data.Directories {
		if dir.Permission == "rw" && (dir.Source == "install_parameter" || dir.Source == "user_granted") &&
			filepath.IsAbs(dir.ID) && filepath.IsAbs(dir.Path) && !seen[dir.ID] {
			result = append(result, dir.target)
			seen[dir.ID] = true
		}
	}
	slices.SortFunc(result, func(a, b target) int { return strings.Compare(a.ID, b.ID) })
	return result, nil
}
