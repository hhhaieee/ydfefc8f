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
	"path/filepath"
	"strconv"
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

// writeInstalledModule 在 dataDir/modules/{id}/ 下写入两个文件，模拟一个已安装模块。
func writeInstalledModule(t *testing.T, dataDir, id, version string) {
	t.Helper()
	dir := filepath.Join(dataDir, moduleDirectory, id)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	manifest, _ := json.Marshal(map[string]any{
		"id": id, "name": "已安装模块", "version": version,
		"description": "来自本机", "api": moduleAPIVersion, "adult": false,
	})
	if err := os.WriteFile(filepath.Join(dir, moduleManifest), manifest, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, moduleEntry), []byte("console.log('installed');"), 0o600); err != nil {
		t.Fatal(err)
	}
}

// githubMock 是一个最小化的 GitHub API 模拟服务。
type githubMock struct {
	mu        sync.Mutex
	modules   []moduleIndexEntry
	indexSHA  string
	repoFiles map[string]map[string][]byte
	tags      map[string]string
	deleted   map[string]bool
	deadRepos  map[string]bool
	noPushRepo bool
	visibility moduleVisibility
	created    int
}

func newGithubMock() *githubMock {
	return &githubMock{
		modules:    []moduleIndexEntry{},
		indexSHA:   "indexsha1",
		repoFiles:  map[string]map[string][]byte{},
		tags:       map[string]string{},
		deleted:    map[string]bool{},
		deadRepos:  map[string]bool{},
		visibility: defaultVisibility(),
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
			doc := githubIndexDoc{Format: moduleIndexFormat, Visibility: m.visibility, Modules: m.modules}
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
				// 目录列举：GET /contents/modules 返回仓库里已有的模块目录列表。
				if file == "modules" {
					seen := map[string]bool{}
					entries := []map[string]any{}
					for key := range m.repoFiles[repo] {
						rest := strings.TrimPrefix(key, "modules/")
						if rest == key {
							continue
						}
						id := strings.SplitN(rest, "/", 2)[0]
						if id == "" || seen[id] {
							continue
						}
						seen[id] = true
						entries = append(entries, map[string]any{
							"name": id, "type": "dir", "path": "modules/" + id,
						})
					}
					if len(entries) == 0 {
						w.WriteHeader(http.StatusNotFound)
						io.WriteString(w, `{"message":"Not Found"}`)
						return
					}
					json.NewEncoder(w).Encode(entries)
					return
				}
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
				m.visibility = doc.Visibility.normalize()
			}
				io.WriteString(w, `{"content":{"sha":"newsha"}}`)
				return
			}
			if r.Method == http.MethodDelete {
				delete(m.repoFiles[repo], file)
				w.WriteHeader(http.StatusOK)
				io.WriteString(w, `{}`)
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
			// /repos/{owner}/{repo}：deadRepos 里的仓库返回 404，模拟被彻底删除的死链。
			if m.deadRepos[strings.TrimPrefix(p, "/repos/")] {
				w.WriteHeader(http.StatusNotFound)
				io.WriteString(w, `{"message":"Not Found"}`)
				return
			}
			push := !m.noPushRepo
			io.WriteString(w, `{"default_branch":"main","permissions":{"push":`+strconv.FormatBool(push)+`}}`)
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
		if result["id"] != "demo" || result["path"] != "modules/demo" {
			t.Errorf("unexpected result: %v", result)
		}
		// 单仓库：不创建独立仓库，文件写到 modules/demo/ 下。
		if m.created != 0 {
			t.Errorf("no repo should be created, got %d", m.created)
		}
		if m.repoFiles["hhhaieee/l7yw8eyh3"]["modules/demo/"+moduleManifest] == nil {
			t.Error("manifest.json not written to single repo")
		}
		if m.repoFiles["hhhaieee/l7yw8eyh3"]["modules/demo/"+moduleEntry] == nil {
			t.Error("main.js not written to single repo")
		}
		if len(m.modules) != 1 || m.modules[0].ID != "demo" || m.modules[0].Path != "modules/demo" {
			t.Fatalf("index not updated: %+v", m.modules)
		}
		if len(m.modules[0].SHA256[moduleManifest]) != 64 {
			t.Error("manifest sha256 not set")
		}

		// 同 id 再上传更高版本：覆盖目录文件，索引里旧版本条目被替换，只保留新版本一条。
		zip2 := testModuleZip(t, "demo", "1.3")
		file2 := writeTempModule(t, zip2)
		result2, err := engine.manageUploadModule(ctx, "tok", file2)
		if err != nil {
			t.Fatalf("second upload failed: %v", err)
		}
		if result2["version"] != "1.3" {
			t.Errorf("unexpected version: %v", result2["version"])
		}
		if m.created != 0 {
			t.Errorf("no repo should be created, got %d", m.created)
		}
		if len(m.modules) != 1 || m.modules[0].Version != "1.3" {
			t.Errorf("expected 1 latest index entry, got %+v", m.modules)
		}

		// 下架：移除该模块条目。
		removed, err := engine.manageRemoveModule(ctx, "tok", "demo")
		if err != nil {
			t.Fatalf("remove failed: %v", err)
		}
		if removed["removed"] != 1 {
			t.Errorf("expected 1 removed, got %v", removed["removed"])
		}
		if len(m.modules) != 0 {
			t.Errorf("expected empty index, got %d", len(m.modules))
		}
	})
}

func TestManageUploadInstalledModule(t *testing.T) {
	withGithubMock(t, func(engine *nativeEngine, m *githubMock) {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		dataDir := t.TempDir()
		engine.downloader = &Downloader{cfg: Config{dataDir: dataDir}}
		writeInstalledModule(t, dataDir, "demo", "2.5")

		result, err := engine.manageUploadInstalledModule(ctx, "tok", "demo")
		if err != nil {
			t.Fatalf("upload installed failed: %v", err)
		}
		if result["id"] != "demo" || result["version"] != "2.5" || result["path"] != "modules/demo" {
			t.Errorf("unexpected result: %v", result)
		}
		if m.created != 0 {
			t.Errorf("no repo should be created, got %d", m.created)
		}
		if m.repoFiles["hhhaieee/l7yw8eyh3"]["modules/demo/"+moduleManifest] == nil ||
			m.repoFiles["hhhaieee/l7yw8eyh3"]["modules/demo/"+moduleEntry] == nil {
			t.Error("installed module files not written to single repo")
		}
		if len(m.modules) != 1 || m.modules[0].ID != "demo" || m.modules[0].Version != "2.5" {
			t.Fatalf("index not updated: %+v", m.modules)
		}

		// 不存在的已安装模块应给出清晰错误，而不是误传其它文件。
		if _, err := engine.manageUploadInstalledModule(ctx, "tok", "ghost"); err == nil {
			t.Error("uploading a non-installed module should fail")
		}
	})
}

func TestManageUploadDuplicateIsSkipped(t *testing.T) {
	withGithubMock(t, func(engine *nativeEngine, m *githubMock) {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		zipData := testModuleZip(t, "demo", "1.2")
		file := writeTempModule(t, zipData)

		first, err := engine.manageUploadModule(ctx, "tok", file)
		if err != nil {
			t.Fatalf("first upload failed: %v", err)
		}
		if first["duplicate"] != false {
			t.Fatalf("first upload should not be duplicate: %v", first["duplicate"])
		}
		if len(m.modules) != 1 {
			t.Fatalf("expected 1 index entry after first upload, got %d", len(m.modules))
		}

		// 一模一样的模块再传一次：应标记 duplicate，索引条目数不变。
		same, err := engine.manageUploadModule(ctx, "tok", file)
		if err != nil {
			t.Fatalf("duplicate upload failed: %v", err)
		}
		if same["duplicate"] != true {
			t.Errorf("second identical upload should be duplicate: %v", same)
		}
		if len(m.modules) != 1 {
			t.Errorf("duplicate upload must not append index, got %d entries", len(m.modules))
		}

		// 同版本但 main.js 内容有变：应原地替换，索引仍只有 1 条。
		manifest, _ := json.Marshal(map[string]any{
			"id": "demo", "name": "测试模块", "version": "1.2",
			"description": "演示", "api": moduleAPIVersion, "adult": true,
		})
		var buffer bytes.Buffer
		archive := zip.NewWriter(&buffer)
		for name, data := range map[string][]byte{moduleManifest: manifest, moduleEntry: []byte("console.log('changed');")} {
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
		changedFile := writeTempModule(t, buffer.Bytes())
		updated, err := engine.manageUploadModule(ctx, "tok", changedFile)
		if err != nil {
			t.Fatalf("changed upload failed: %v", err)
		}
		if updated["duplicate"] != false {
			t.Errorf("changed content should not be duplicate: %v", updated["duplicate"])
		}
		if len(m.modules) != 1 {
			t.Errorf("same id+version should replace in place, got %d entries", len(m.modules))
		}
	})
}

func TestManageSetVisibility(t *testing.T) {
	withGithubMock(t, func(engine *nativeEngine, m *githubMock) {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()

		// 只开普通。
		result, err := engine.manageSetVisibility(ctx, "tok", true, false)
		if err != nil {
			t.Fatalf("set visibility failed: %v", err)
		}
		if result["normal"] != true || result["adult"] != false {
			t.Errorf("unexpected result: %v", result)
		}
		if m.visibility.Normal != true || m.visibility.Adult != false {
			t.Errorf("visibility not persisted: %+v", m.visibility)
		}

		// 两类都关应被拒绝，且不改动现有配置。
		if _, err := engine.manageSetVisibility(ctx, "tok", false, false); err == nil {
			t.Error("closing both categories should fail")
		}
		if m.visibility.Normal != true || m.visibility.Adult != false {
			t.Errorf("failed set should not change visibility: %+v", m.visibility)
		}

		// 上传模块后 visibility 仍需保留（不能被写回时抹掉）。
		file := writeTempModule(t, testModuleZip(t, "demo", "1.0.0"))
		if _, err := engine.manageUploadModule(ctx, "tok", file); err != nil {
			t.Fatalf("upload failed: %v", err)
		}
		if m.visibility.Normal != true || m.visibility.Adult != false {
			t.Errorf("upload should preserve visibility: %+v", m.visibility)
		}
	})
}

func TestManageDeleteDeletesFilesNotRepo(t *testing.T) {
	withGithubMock(t, func(engine *nativeEngine, m *githubMock) {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()

		file := writeTempModule(t, testModuleZip(t, "vipmov", "1.0.0"))
		if _, err := engine.manageUploadModule(ctx, "tok", file); err != nil {
			t.Fatalf("upload failed: %v", err)
		}
		if m.repoFiles["hhhaieee/l7yw8eyh3"]["modules/vipmov/"+moduleManifest] == nil {
			t.Fatal("manifest not written")
		}

		// 彻底删除：删目录文件 + 移除索引，但不删任何仓库。
		result, err := engine.manageDeleteModuleRepo(ctx, "tok", "vipmov")
		if err != nil {
			t.Fatalf("delete failed: %v", err)
		}
		if result["removed"] != 1 {
			t.Errorf("expected 1 removed, got %v", result["removed"])
		}
		files, _ := result["deletedFiles"].([]string)
		if len(files) != 2 {
			t.Errorf("expected 2 files deleted, got %v", files)
		}
		if len(m.deleted) != 0 {
			t.Errorf("no repo should be deleted, got %v", m.deleted)
		}
		if m.repoFiles["hhhaieee/l7yw8eyh3"]["modules/vipmov/"+moduleManifest] != nil ||
			m.repoFiles["hhhaieee/l7yw8eyh3"]["modules/vipmov/"+moduleEntry] != nil {
			t.Error("module directory files should be gone")
		}
		if len(m.modules) != 0 {
			t.Errorf("expected empty index, got %+v", m.modules)
		}

		// 再次删除已不存在的模块应报错。
		if _, err := engine.manageDeleteModuleRepo(ctx, "tok", "vipmov"); err == nil {
			t.Error("deleting absent module should fail")
		}
	})
}

func TestManageVerifyTokenRequiresRepoWrite(t *testing.T) {
	ctx := context.Background()

	// 仓库存在且 Token 有 push 权限：验证通过，返回登录名。
	withGithubMock(t, func(engine *nativeEngine, m *githubMock) {
		result, err := engine.manageVerifyToken(ctx, "tok")
		if err != nil {
			t.Fatalf("token with push access should pass: %v", err)
		}
		if result["login"] != "hhhaieee" {
			t.Errorf("expected login hhhaieee, got %v", result["login"])
		}
	})

	// Token 有效但对仓库无 push 权限：必须拒绝，避免进管理界面后操作才失败。
	withGithubMock(t, func(engine *nativeEngine, m *githubMock) {
		m.noPushRepo = true
		if _, err := engine.manageVerifyToken(ctx, "tok"); err == nil {
			t.Fatal("token without push access should be rejected")
		}
	})

	// 仓库不可访问（404）：拒绝并提示。
	withGithubMock(t, func(engine *nativeEngine, m *githubMock) {
		m.deadRepos[baibaoManageIndexRepo] = true
		if _, err := engine.manageVerifyToken(ctx, "tok"); err == nil {
			t.Fatal("token with no access to repo should be rejected")
		}
	})
}

func TestManageListRemovedAndRestore(t *testing.T) {
	withGithubMock(t, func(engine *nativeEngine, m *githubMock) {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		file := writeTempModule(t, testModuleZip(t, "demo", "1.2"))
		if _, err := engine.manageUploadModule(ctx, "tok", file); err != nil {
			t.Fatalf("upload failed: %v", err)
		}
		if _, err := engine.manageRemoveModule(ctx, "tok", "demo"); err != nil {
			t.Fatalf("remove failed: %v", err)
		}
		if len(m.modules) != 0 {
			t.Fatalf("expected empty index after remove, got %+v", m.modules)
		}

		listed, err := engine.manageListRemovedModules(ctx, "tok")
		if err != nil {
			t.Fatalf("list removed failed: %v", err)
		}
		items, _ := listed["items"].([]removedModuleSummary)
		if len(items) != 1 || items[0].ID != "demo" || items[0].Version != "1.2" {
			t.Fatalf("expected demo 1.2 in removed list, got %+v", items)
		}

		restored, err := engine.manageRestoreModule(ctx, "tok", "demo")
		if err != nil {
			t.Fatalf("restore failed: %v", err)
		}
		if restored["id"] != "demo" || restored["version"] != "1.2" {
			t.Errorf("unexpected restore result: %v", restored)
		}
		if len(m.modules) != 1 || m.modules[0].ID != "demo" || m.modules[0].Path != "modules/demo" {
			t.Fatalf("index not restored: %+v", m.modules)
		}
		if len(m.modules[0].SHA256[moduleManifest]) != 64 || len(m.modules[0].SHA256[moduleEntry]) != 64 {
			t.Error("hashes not recalculated on restore")
		}

		// 恢复后不应再出现在已下架列表。
		listed, err = engine.manageListRemovedModules(ctx, "tok")
		if err != nil {
			t.Fatalf("second list failed: %v", err)
		}
		if items, _ := listed["items"].([]removedModuleSummary); len(items) != 0 {
			t.Errorf("expected empty removed list, got %+v", items)
		}

		// 文件已被彻底删除的模块无法恢复，应给出清晰错误。
		if _, err := engine.manageRestoreModule(ctx, "tok", "ghost"); err == nil ||
			!strings.Contains(err.Error(), "找不到模块") {
			t.Errorf("expected missing-file error, got %v", err)
		}
	})
}
