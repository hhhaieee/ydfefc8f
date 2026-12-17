package core

import (
	"archive/zip"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestNormalizeModuleTag(t *testing.T) {
	cases := []struct {
		version string
		want    string
		ok      bool
	}{
		{"1.11", "v1.11.0", true},
		{"1.0.445", "v1.0.445", true},
		{"2.0.19", "v2.0.19", true},
		{"3", "v3.0.0", true},
		{"1.2.3.4", "", false},
		{"abc", "", false},
		{"", "", false},
	}
	for _, c := range cases {
		got, ok := normalizeModuleTag(c.version)
		if ok != c.ok || got != c.want {
			t.Errorf("normalizeModuleTag(%q) = %q,%v; want %q,%v", c.version, got, ok, c.want, c.ok)
		}
	}
}

func testModuleZip(t *testing.T, id, version string) []byte {
	t.Helper()
	manifest, _ := json.Marshal(map[string]any{
		"id": id, "name": "测试模块", "version": version,
		"description": "演示", "api": moduleAPIVersion, "adult": true,
	})
	var buffer bytes.Buffer
	archive := zip.NewWriter(&buffer)
	for name, data := range map[string][]byte{moduleManifest: manifest, moduleEntry: []byte("console.log('hi');")} {
		writer, err := archive.Create(name)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := writer.Write(data); err != nil {
			t.Fatal(err)
		}
	}
	if err := archive.Close(); err != nil {
		t.Fatal(err)
	}
	return buffer.Bytes()
}

func writeTempModule(t *testing.T, data []byte) string {
	t.Helper()
	dir := t.TempDir()
	file := dir + "/module.zip"
	if err := os.WriteFile(file, data, 0600); err != nil {
		t.Fatal(err)
	}
	return file
}

// githubMock 是一个最小化的 GitHub API 模拟服务。
type githubMock struct {
	mu        sync.Mutex
	modules   []moduleIndexEntry
	indexSHA  string
	repoFiles map[string]map[string][]byte
	tags      map[string]string
	deleted   map[string]bool
	created   int
}

func newGithubMock() *githubMock {
	return &githubMock{
		modules:   []moduleIndexEntry{},
		indexSHA:  "indexsha1",
		repoFiles: map[string]map[string][]byte{},
		tags:      map[string]string{},
		deleted:   map[string]bool{},
	}
}

func (m *githubMock) handler(t *testing.T) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		m.mu.Lock()
		defer m.mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		p := r.URL.Path
		switch {
		case p == "/user" && r.Method == http.MethodGet:
			io.WriteString(w, `{"login":"hhhaieee"}`)
		case p == "/user/repos" && r.Method == http.MethodPost:
			m.created++
			name := ""
			var in map[string]any
			json.NewDecoder(r.Body).Decode(&in)
			name, _ = in["name"].(string)
			io.WriteString(w, `{"full_name":"hhhaieee/`+name+`"}`)
		case p == "/repos/hhhaieee/l7yw8eyh3/contents/index.json" && r.Method == http.MethodGet:
			doc := githubIndexDoc{Format: moduleIndexFormat, Modules: m.modules}
			raw, _ := json.Marshal(doc)
			resp := map[string]any{"content": base64.StdEncoding.EncodeToString(raw), "sha": m.indexSHA}
			json.NewEncoder(w).Encode(resp)
		case strings.HasPrefix(p, "/repos/") && strings.Count(p, "/") == 3 && r.Method == http.MethodDelete:
			// /repos/{owner}/{repo} 删除仓库。
			m.deleted[strings.TrimPrefix(p, "/repos/")] = true
			w.WriteHeader(http.StatusNoContent)
		case strings.HasPrefix(p, "/repos/") && strings.Contains(p, "/contents/"):
			parts := strings.SplitN(strings.TrimPrefix(p, "/repos/"), "/contents/", 2)
			repo, file := parts[0], parts[1]
			if m.repoFiles[repo] == nil {
				m.repoFiles[repo] = map[string][]byte{}
			}
			if r.Method == http.MethodGet {
				data, ok := m.repoFiles[repo][file]
				if !ok {
					w.WriteHeader(http.StatusNotFound)
					io.WriteString(w, `{"message":"Not Found"}`)
					return
				}
				resp := map[string]any{"content": base64.StdEncoding.EncodeToString(data), "sha": file + "sha"}
				json.NewEncoder(w).Encode(resp)
				return
			}
			if r.Method == http.MethodPut {
				var in struct {
					Content string `json:"content"`
				}
				json.NewDecoder(r.Body).Decode(&in)
				data, err := base64.StdEncoding.DecodeString(in.Content)
				if err != nil {
					t.Errorf("bad base64: %v", err)
				}
				m.repoFiles[repo][file] = data
				if repo == "hhhaieee/l7yw8eyh3" && file == "index.json" {
					var doc githubIndexDoc
					json.Unmarshal(data, &doc)
					m.modules = doc.Modules
				}
				io.WriteString(w, `{"content":{"sha":"newsha"}}`)
				return
			}
		case strings.HasPrefix(p, "/repos/") && strings.HasSuffix(p, "/git/ref/heads/main"):
			io.WriteString(w, `{"object":{"sha":"commit123"}}`)
		case strings.HasPrefix(p, "/repos/") && strings.HasSuffix(p, "/git/refs") && r.Method == http.MethodPost:
			var in struct {
				Ref string `json:"ref"`
				SHA string `json:"sha"`
			}
			json.NewDecoder(r.Body).Decode(&in)
			m.tags[in.Ref] = in.SHA
			w.WriteHeader(http.StatusCreated)
			io.WriteString(w, `{"ref":"`+in.Ref+`"}`)
		case p == "/repos/hhhaieee/lysen7g7" || (strings.HasPrefix(p, "/repos/") && !strings.Contains(p, "/") && r.Method == http.MethodGet):
			io.WriteString(w, `{"default_branch":"main"}`)
		case strings.HasPrefix(p, "/repos/hhhaieee/") && r.Method == http.MethodGet && strings.Count(p, "/") == 3:
			// /repos/{owner}/{repo}
			io.WriteString(w, `{"default_branch":"main"}`)
		default:
			// 兜底：把 /repos/{owner}/{repo} 视为 default_branch 查询。
			if r.Method == http.MethodGet && strings.HasPrefix(p, "/repos/") && strings.Count(p, "/") == 3 {
				io.WriteString(w, `{"default_branch":"main"}`)
				return
			}
			t.Errorf("unexpected request: %s %s", r.Method, p)
			w.WriteHeader(http.StatusNotFound)
			io.WriteString(w, `{"message":"unexpected"}`)
		}
	})
}

func withGithubMock(t *testing.T, fn func(engine *nativeEngine, m *githubMock)) {
	t.Helper()
	old := githubAPIBaseOverride
	mock := newGithubMock()
	server := httptest.NewServer(mock.handler(t))
	defer server.Close()
	githubAPIBaseOverride = server.URL
	defer func() { githubAPIBaseOverride = old }()
	engine := &nativeEngine{}
	fn(engine, mock)
}

func TestManageUploadAndRemove(t *testing.T) {
	withGithubMock(t, func(engine *nativeEngine, m *githubMock) {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		zip := testModuleZip(t, "demo", "1.2")
		file := writeTempModule(t, zip)

		result, err := engine.manageUploadModule(ctx, "tok", file)
		if err != nil {
			t.Fatalf("upload failed: %v", err)
		}
		if result["id"] != "demo" || result["tag"] != "v1.2.0" {
			t.Errorf("unexpected result: %v", result)
		}
		if m.created != 1 {
			t.Errorf("expected 1 repo created, got %d", m.created)
		}
		if len(m.modules) != 1 || m.modules[0].ID != "demo" {
			t.Fatalf("index not updated: %+v", m.modules)
		}
		if len(m.modules[0].SHA256[moduleManifest]) != 64 {
			t.Error("manifest sha256 not set")
		}
		if len(m.tags) != 1 {
			t.Errorf("expected tag created, got %v", m.tags)
		}

		// 复用仓库：同 id 再上传更高版本，不应新建仓库。
		zip2 := testModuleZip(t, "demo", "1.3")
		file2 := writeTempModule(t, zip2)
		result2, err := engine.manageUploadModule(ctx, "tok", file2)
		if err != nil {
			t.Fatalf("second upload failed: %v", err)
		}
		if result2["tag"] != "v1.3.0" {
			t.Errorf("unexpected tag: %v", result2["tag"])
		}
		if m.created != 1 {
			t.Errorf("reused repo expected, created=%d", m.created)
		}
		if len(m.modules) != 2 {
			t.Errorf("expected 2 index entries, got %d", len(m.modules))
		}

		// 下架：移除所有 demo 版本。
		removed, err := engine.manageRemoveModule(ctx, "tok", "demo")
		if err != nil {
			t.Fatalf("remove failed: %v", err)
		}
		if removed["removed"] != 2 {
			t.Errorf("expected 2 removed, got %v", removed["removed"])
		}
		if len(m.modules) != 0 {
			t.Errorf("expected empty index, got %d", len(m.modules))
		}
	})
}

func TestManageDeleteModuleRepo(t *testing.T) {
	withGithubMock(t, func(engine *nativeEngine, m *githubMock) {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		// 上传两个模块：demo 与 keep。
		for _, id := range []string{"demo", "keep"} {
			file := writeTempModule(t, testModuleZip(t, id, "1.0"))
			if _, err := engine.manageUploadModule(ctx, "tok", file); err != nil {
				t.Fatalf("upload %s failed: %v", id, err)
			}
		}
		if len(m.modules) != 2 {
			t.Fatalf("expected 2 modules, got %d", len(m.modules))
		}

		// 彻底删除 demo：其仓库被删，索引只留 keep。
		result, err := engine.manageDeleteModuleRepo(ctx, "tok", "demo")
		if err != nil {
			t.Fatalf("delete failed: %v", err)
		}
		if result["removed"] != 1 {
			t.Errorf("expected 1 removed, got %v", result["removed"])
		}
		repos, _ := result["deletedRepos"].([]string)
		if len(repos) != 1 {
			t.Errorf("expected 1 deleted repo, got %v", repos)
		}
		if len(m.deleted) != 1 {
			t.Errorf("expected 1 repo deleted in mock, got %v", m.deleted)
		}
		if len(m.modules) != 1 || m.modules[0].ID != "keep" {
			t.Errorf("index after delete = %+v", m.modules)
		}

		// 再次删除已不存在的模块应报错。
		if _, err := engine.manageDeleteModuleRepo(ctx, "tok", "demo"); err == nil {
			t.Error("deleting absent module should fail")
		}
	})
}
