package main

import (
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"math"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"time"
)

const keepFree = 2 << 30

type fileRules struct {
	Media []string `json:"media"`
	Prune []string `json:"prune"`
}

type fileCopy struct {
	source, target string
	info           fs.FileInfo
	media          bool
}

func openArchive(root *os.Root, name string) (*os.Root, error) {
	if err := root.Mkdir(name, 0755); err != nil && !errors.Is(err, fs.ErrExist) {
		return nil, err
	}
	info, err := root.Lstat(name)
	if err != nil {
		return nil, err
	}
	if !info.IsDir() {
		return nil, fmt.Errorf("备份归档目录无效：%s", name)
	}
	return root.OpenRoot(name)
}

func makePlan(ctx context.Context, src, dst *os.Root, rules fileRules) ([]fileCopy, int64, error) {
	var plan []fileCopy
	var total int64
	err := fs.WalkDir(src.FS(), ".", func(path string, entry fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		name := entry.Name()
		if entry.IsDir() {
			for _, pattern := range rules.Prune {
				if matched, _ := filepath.Match(pattern, name); path != "." && matched {
					return fs.SkipDir
				}
			}
			return nil
		}
		ext := strings.ToLower(strings.TrimPrefix(filepath.Ext(name), "."))
		if !entry.Type().IsRegular() || name == ".DS_Store" || strings.HasPrefix(name, "._") || ext == "thm" || ext == "lrv" {
			return nil
		}
		info, err := entry.Info()
		if err != nil {
			return err
		}
		media := slices.Contains(rules.Media, ext)
		folder := "其它文件"
		if media {
			folder = "媒体"
		}
		dest := filepath.Join(folder, path)
		existing, err := dst.Lstat(dest)
		switch {
		case errors.Is(err, fs.ErrNotExist):
		case err != nil:
			return err
		case !existing.Mode().IsRegular():
			return fmt.Errorf("目标存在非普通文件：%s", dest)
		case matches(existing, info):
			return nil
		}
		if info.Size() > math.MaxInt64-total {
			return errors.New("本次备份大小超出可统计范围")
		}
		total += info.Size()
		plan = append(plan, fileCopy{source: path, target: dest, info: info, media: media})
		return nil
	})
	slices.SortStableFunc(plan, func(a, b fileCopy) int {
		if a.media == b.media {
			return 0
		}
		if a.media {
			return -1
		}
		return 1
	})
	return plan, total, err
}

func matches(a, b fs.FileInfo) bool {
	return a.Size() == b.Size() && a.ModTime().Equal(b.ModTime())
}

func freeBytes(root *os.Root) (uint64, error) {
	f, err := root.Open(".")
	if err != nil {
		return 0, err
	}
	defer f.Close()
	var stats syscall.Statfs_t
	if err := syscall.Fstatfs(int(f.Fd()), &stats); err != nil {
		return 0, err
	}
	return stats.Bavail * uint64(stats.Bsize), nil
}

func copyOne(src, dst *os.Root, file fileCopy, check func() error, advance func(int)) error {
	input, err := src.Open(file.source)
	if err != nil {
		return err
	}
	defer input.Close()
	info, err := input.Stat()
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() || !os.SameFile(info, file.info) || !matches(info, file.info) {
		return fmt.Errorf("扫描后源文件发生变化：%s", file.source)
	}

	parent := filepath.Dir(file.target)
	if err := dst.MkdirAll(parent, 0755); err != nil {
		return err
	}
	temporary := filepath.Join(parent, ".usbbackup-"+rand.Text()+".partial")
	output, err := dst.OpenFile(temporary, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0644)
	if err != nil {
		return err
	}
	defer dst.Remove(temporary)
	defer output.Close()
	buffer := make([]byte, 256*1024)
	var copied int64
	for {
		if err := check(); err != nil {
			return err
		}
		n, readErr := input.Read(buffer)
		if n > 0 {
			copied += int64(n)
			if copied > file.info.Size() {
				return fmt.Errorf("读卡时源文件增大：%s", file.source)
			}
			if _, err := output.Write(buffer[:n]); err != nil {
				return err
			}
			advance(n)
		}
		if readErr == io.EOF {
			break
		}
		if readErr != nil {
			return readErr
		}
	}
	latest, err := src.Lstat(file.source)
	if err != nil {
		return err
	}
	if copied != file.info.Size() || !os.SameFile(latest, file.info) || !matches(latest, file.info) {
		return fmt.Errorf("读取期间源文件发生变化：%s", file.source)
	}
	if err := dst.Chtimes(temporary, info.ModTime(), info.ModTime()); err != nil {
		return err
	}
	if err := output.Sync(); err != nil {
		return err
	}
	if err := output.Close(); err != nil {
		return err
	}
	if err := check(); err != nil {
		return err
	}
	if err := dst.Rename(temporary, file.target); err != nil {
		return err
	}
	directory, err := dst.Open(parent)
	if err != nil {
		return err
	}
	defer directory.Close()
	return directory.Sync()
}

func differentFilesystems(src, dst *os.Root) error {
	a, err := src.Stat(".")
	if err != nil {
		return err
	}
	b, err := dst.Stat(".")
	if err != nil {
		return err
	}
	if a.Sys().(*syscall.Stat_t).Dev == b.Sys().(*syscall.Stat_t).Dev {
		return errors.New("备份源和目的地处于同一文件系统，请选择 NAS 内部共享目录")
	}
	return nil
}

func copyPartition(ctx context.Context, srcInfo source, dest target, rules fileRules, check func(bool) error, report func(string, int64, int64, int64)) (bool, error) {
	src, err := os.OpenRoot(srcInfo.path)
	if err != nil {
		return false, err
	}
	defer src.Close()
	destination, err := os.OpenRoot(dest.Path)
	if err != nil {
		return false, err
	}
	defer destination.Close()
	if err := differentFilesystems(src, destination); err != nil {
		return false, err
	}
	archive, err := openArchive(destination, "USB自动备份")
	if err != nil {
		return false, err
	}
	defer archive.Close()
	dst, err := openArchive(archive, srcInfo.key)
	if err != nil {
		return false, err
	}
	defer dst.Close()

	report("scanning", 0, 0, 0)
	plan, total, err := makePlan(ctx, src, dst, rules)
	if err != nil {
		return false, err
	}
	if err := check(true); err != nil {
		return false, err
	}
	if len(plan) == 0 {
		return false, nil
	}
	report("checking_space", 0, total, 0)
	free, err := freeBytes(dst)
	if err != nil {
		return false, err
	}
	if free < uint64(total)+keepFree {
		return false, errors.New("目的地空间不足，需容纳待传文件并预留 2 GiB")
	}

	var copied, lastBytes int64
	phase := ""
	lastUpdate := time.Now()
	for _, file := range plan {
		next := "copying_other"
		if file.media {
			next = "copying_media"
		}
		if phase != next {
			report(next, copied, total, 0)
			phase = next
		}
		err := copyOne(src, dst, file, func() error { return check(false) }, func(n int) {
			copied += int64(n)
			if elapsed := time.Since(lastUpdate); elapsed >= time.Second {
				speed := int64(float64(copied-lastBytes) / elapsed.Seconds())
				report(phase, copied, total, speed)
				lastBytes, lastUpdate = copied, time.Now()
			}
		})
		if err != nil {
			return false, err
		}
	}
	report("finalizing", copied, total, 0)
	return true, check(true)
}
