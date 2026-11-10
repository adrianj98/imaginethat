package folder_test

import (
	"context"
	"io"
	"os"
	"path/filepath"
	"testing"

	"github.com/adrianm/imagethat/core/errcode"
	"github.com/adrianm/imagethat/core/source"
	_ "github.com/adrianm/imagethat/core/source/folder"
	"github.com/adrianm/imagethat/core/source/sourcetest"
	"github.com/adrianm/imagethat/core/vault"
)

func connect(t *testing.T, dir string) source.Source {
	t.Helper()
	typ, ok := source.Lookup("folder")
	if !ok {
		t.Fatal("folder type is not registered")
	}
	src, err := typ.Connect(context.Background(), source.Config{ID: "x", Values: map[string]string{"path": dir}}, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { src.Close() })
	return src
}

func TestContract(t *testing.T) {
	sourcetest.Run(t, func(t *testing.T) source.Source { return connect(t, t.TempDir()) })
}

func TestTypeInfo(t *testing.T) {
	typ, _ := source.Lookup("folder")
	info := typ.Info()
	if info.ID != "folder" || info.Section != source.SectionFolders {
		t.Errorf("Info = %+v", info)
	}
	f := typ.Fields()
	if len(f) != 1 || f[0].ID != "path" || f[0].Kind != source.FieldFolder || !f[0].Required {
		t.Errorf("Fields = %+v", f)
	}
}

func TestConnectMissingFolder(t *testing.T) {
	typ, _ := source.Lookup("folder")
	_, err := typ.Connect(context.Background(), source.Config{Values: map[string]string{"path": filepath.Join(t.TempDir(), "nope")}}, nil)
	if errcode.Code(err) != errcode.NotFound {
		t.Errorf("err=%v code=%q, want not_found", err, errcode.Code(err))
	}
}

func TestUnicodeAndSpaces(t *testing.T) {
	src := connect(t, t.TempDir())
	sourcetest.Seed(t, src, "é b.jpg", []byte("abc"))
	entries, err := src.List(context.Background(), "")
	if err != nil || len(entries) != 1 || entries[0].Name != "é b.jpg" {
		t.Fatalf("List = %+v, %v", entries, err)
	}
	f, err := src.Open(context.Background(), "é b.jpg")
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	buf := make([]byte, 3)
	n, err := f.ReadAt(buf, 0)
	if (err != nil && err != io.EOF) || string(buf[:n]) != "abc" {
		t.Errorf("read %q, %v", buf[:n], err)
	}
}

func TestHiddenFilesSkipped(t *testing.T) {
	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, ".DS_Store"), []byte("x"), 0o600)
	os.WriteFile(filepath.Join(dir, "a.jpg"), []byte("x"), 0o600)
	entries, err := connect(t, dir).List(context.Background(), "")
	if err != nil || len(entries) != 1 || entries[0].Name != "a.jpg" {
		t.Errorf("List = %+v, %v", entries, err)
	}
}

func TestTraversalRejected(t *testing.T) {
	src := connect(t, t.TempDir())
	if _, err := src.List(context.Background(), "../"); errcode.Code(err) != errcode.InvalidPath {
		t.Errorf("List(../): %v", err)
	}
	if _, err := src.Open(context.Background(), "a/../../x"); errcode.Code(err) != errcode.InvalidPath {
		t.Errorf("Open(a/../../x): %v", err)
	}
}

func TestCreateIsAtomic(t *testing.T) {
	src := connect(t, t.TempDir())
	ctx := context.Background()
	w, err := src.(source.Writer).Create(ctx, "new/dir/a.jpg")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := w.Write([]byte("partial")); err != nil {
		t.Fatal(err)
	}
	if entries, _ := src.List(ctx, "new/dir"); len(entries) != 0 {
		t.Errorf("partial file visible: %+v", entries)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	if entries, _ := src.List(ctx, "new/dir"); len(entries) != 1 || entries[0].Name != "a.jpg" {
		t.Errorf("after Close: %+v", entries)
	}
}

func TestRenameOntoExistingFails(t *testing.T) {
	src := connect(t, t.TempDir())
	sourcetest.Seed(t, src, "a.jpg", []byte("a"))
	sourcetest.Seed(t, src, "b.jpg", []byte("b"))
	if err := src.(source.Writer).Rename(context.Background(), "a.jpg", "b.jpg"); errcode.Code(err) != errcode.Exists {
		t.Errorf("err=%v, want exists", err)
	}
}

func TestVaultRootMarked(t *testing.T) {
	dir := t.TempDir()
	copyDir(t, "../../vault/testdata/vault", filepath.Join(dir, "v"))
	entries, err := connect(t, dir).List(context.Background(), "")
	if err != nil || len(entries) != 1 || !entries[0].VaultRoot || entries[0].Kind != source.KindDir {
		t.Errorf("List = %+v, %v", entries, err)
	}
}

func TestVaultFSOpensFixture(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "vault")
	copyDir(t, "../../vault/testdata/vault", dir)
	src := connect(t, filepath.Dir(dir))
	vs, ok := src.(source.VaultStorage)
	if !ok {
		t.Fatal("folder source is not a VaultStorage")
	}
	fs, err := vs.VaultFS("vault")
	if err != nil {
		t.Fatal(err)
	}
	sess, err := vault.Open(fs, "test-password-123")
	if err != nil {
		t.Fatal(err)
	}
	defer sess.Close()
	files, err := sess.ListDir("")
	if err != nil || len(files) == 0 {
		t.Errorf("ReadDir = %+v, %v", files, err)
	}
	if got := vs.VaultKey("vault"); got != dir {
		t.Errorf("VaultKey = %q, want %q", got, dir)
	}
}

func copyDir(t *testing.T, from, to string) {
	t.Helper()
	if err := os.CopyFS(to, os.DirFS(from)); err != nil {
		t.Fatal(err)
	}
}

func TestContentTypeFromExtension(t *testing.T) {
	src := connect(t, t.TempDir())
	sourcetest.Seed(t, src, "clip.mov", []byte("x"))
	entries, err := src.List(context.Background(), "")
	if err != nil || len(entries) != 1 || entries[0].Kind != source.KindVideo || entries[0].ContentType != "video/quicktime" {
		t.Errorf("List = %+v, %v", entries, err)
	}
}

func TestAbortLeavesNothing(t *testing.T) {
	dir := t.TempDir()
	src := connect(t, dir)
	w, err := src.(source.Writer).Create(context.Background(), "sub/a.jpg")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := w.Write([]byte("partial")); err != nil {
		t.Fatal(err)
	}
	if err := w.(source.Aborter).Abort(); err != nil {
		t.Fatal(err)
	}
	left, err := os.ReadDir(filepath.Join(dir, "sub"))
	if err != nil || len(left) != 0 {
		t.Errorf("after Abort sub holds %v, %v; want nothing", left, err)
	}
}

func TestCreateOverwritesAndAbortKeepsOriginal(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	src := connect(t, dir)
	sourcetest.Seed(t, src, "a.jpg", []byte("original"))

	w, _ := src.(source.Writer).Create(ctx, "a.jpg")
	w.Write([]byte("replacement"))
	if err := w.(source.Aborter).Abort(); err != nil {
		t.Fatal(err)
	}
	if b, _ := os.ReadFile(filepath.Join(dir, "a.jpg")); string(b) != "original" {
		t.Errorf("after Abort the file holds %q, want original", b)
	}

	sourcetest.Seed(t, src, "a.jpg", []byte("new"))
	if b, _ := os.ReadFile(filepath.Join(dir, "a.jpg")); string(b) != "new" {
		t.Errorf("after overwrite the file holds %q, want new", b)
	}
}

func TestFolderWriterRepeatCalls(t *testing.T) {
	dir := t.TempDir()
	src := connect(t, dir)
	w, _ := src.(source.Writer).Create(context.Background(), "a.jpg")
	w.Write([]byte("x"))
	first := w.Close()
	if again := w.(source.Aborter).Abort(); again != first {
		t.Errorf("Abort after Close = %v, want %v", again, first)
	}
	if b, _ := os.ReadFile(filepath.Join(dir, "a.jpg")); string(b) != "x" {
		t.Errorf("file holds %q, want x", b)
	}
}

func TestNameAvailableNormalize(t *testing.T) {
	dir := t.TempDir()
	cfg := source.Config{Values: map[string]string{"path": filepath.Join(dir, "sub", "..", "pics")}}
	if got := folder.Default.DisplayName(cfg); got != "pics" {
		t.Errorf("DisplayName = %q", got)
	}
	if folder.Default.Available(cfg) {
		t.Error("Available for a missing folder")
	}
	if got := folder.Default.Normalize(cfg.Values)["path"]; got != filepath.Join(dir, "pics") {
		t.Errorf("Normalize = %q", got)
	}
	if !folder.Default.Available(source.Config{Values: map[string]string{"path": dir}}) {
		t.Error("not Available for an existing folder")
	}
}
