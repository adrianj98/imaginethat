package transfer

import (
	"bytes"
	"context"
	"errors"
	"io"
	"io/fs"
	"strings"
	"testing"
	"time"

	"github.com/adrianm/imagethat/core/drive"
	"github.com/adrianm/imagethat/core/drive/drivetest"
	"github.com/adrianm/imagethat/core/xfer"
)

func newDrive(t *testing.T) (*drivetest.Server, *drive.Client, string) {
	t.Helper()
	srv := drivetest.New()
	t.Cleanup(srv.Close)
	return srv, srv.Client(), srv.AddFolder("root", "Photos")
}

func readAll(t *testing.T, open xfer.Opener) ([]byte, error) {
	t.Helper()
	r := xfer.NewReader(context.Background(), open, quick())
	defer r.Close()
	return io.ReadAll(r)
}

func TestDriveRoundTrip(t *testing.T) {
	srv, c, root := newDrive(t)
	want := pattern(40, 700_000)
	res, err := Copy(context.Background(), DriveDest(c, root), "trip/day1/photo.jpg", mem(want), quick())
	if err != nil || res.Skipped {
		t.Fatalf("copy: %+v, %v", res, err)
	}
	trip := srv.Lookup(root, "trip")
	day := srv.Lookup(trip, "day1")
	id := srv.Lookup(day, "photo.jpg")
	if id == "" || !bytes.Equal(srv.Content(id), want) {
		t.Fatalf("on Drive: id %q, content equal %v", id, bytes.Equal(srv.Content(id), want))
	}
	for _, name := range srv.Children(day) {
		if strings.HasPrefix(name, tempPrefix) {
			t.Errorf("temp file left: %s", name)
		}
	}
	got, err := readAll(t, DriveOpener(c, id))
	if err != nil || !bytes.Equal(got, want) {
		t.Errorf("DriveOpener read back: %v, equal %v", err, bytes.Equal(got, want))
	}
	if res, err := Copy(context.Background(), DriveDest(c, root), "trip/day1/photo.jpg", mem(want), quick()); err != nil || !res.Skipped {
		t.Errorf("second copy: %+v, %v; want skipped", res, err)
	}
}

func TestDriveRefusesExisting(t *testing.T) {
	srv, c, root := newDrive(t)
	srv.AddFile(root, "a.jpg", "image/jpeg", []byte("first"))
	d := DriveDest(c, root)
	if _, err := d.Put(context.Background(), "a.jpg", strings.NewReader("second")); !errors.Is(err, fs.ErrExist) {
		t.Fatalf("err = %v, want fs.ErrExist", err)
	}
	if len(srv.Children(root)) != 1 {
		t.Errorf("folder holds %v, want just the first file", srv.Children(root))
	}
}

// Drive allows two files with one name. A copy must not add a third, and
// must not guess which one is meant.
func TestDriveDuplicateNamesAreAConflict(t *testing.T) {
	srv, c, root := newDrive(t)
	srv.AddFile(root, "twin.jpg", "image/jpeg", []byte("one"))
	srv.AddFile(root, "twin.jpg", "image/jpeg", []byte("two"))
	if _, err := Copy(context.Background(), DriveDest(c, root), "twin.jpg", mem([]byte("one")), quick()); !errors.Is(err, ErrConflict) {
		t.Fatalf("err = %v, want ErrConflict", err)
	}
	if n := len(srv.Children(root)); n != 2 {
		t.Errorf("folder holds %d files, want the 2 that were there", n)
	}
}

func TestDriveCancelledUploadLeavesNothing(t *testing.T) {
	srv, c, root := newDrive(t)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := DriveDest(c, root).Put(ctx, "c.jpg", bytes.NewReader(pattern(41, 100_000))); !errors.Is(err, context.Canceled) {
		t.Fatalf("err = %v, want context.Canceled", err)
	}
	if kids := srv.Children(root); len(kids) != 0 {
		t.Errorf("left %v", kids)
	}
}

func TestDriveSizeAndRemove(t *testing.T) {
	srv, c, root := newDrive(t)
	d := DriveDest(c, root)
	if _, err := d.Size(context.Background(), "none.jpg"); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("Size of nothing = %v, want fs.ErrNotExist", err)
	}
	if _, err := d.Size(context.Background(), "no/folder.jpg"); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("Size under a missing folder = %v, want fs.ErrNotExist", err)
	}
	srv.AddFile(root, "f.jpg", "image/jpeg", []byte("12345"))
	if n, err := d.Size(context.Background(), "f.jpg"); n != 5 || err != nil {
		t.Errorf("Size = %d, %v", n, err)
	}
	if err := d.Remove(context.Background(), "f.jpg"); err != nil {
		t.Fatal(err)
	}
	if kids := srv.Children(root); len(kids) != 0 {
		t.Errorf("Remove left %v", kids)
	}
}

func TestDriveSweepsStaleTemps(t *testing.T) {
	srv, c, root := newDrive(t)
	old := srv.AddFile(root, tempPrefix+"old", "application/octet-stream", []byte("x"))
	srv.SetModified(old, time.Now().Add(-25*time.Hour))
	fresh := srv.AddFile(root, tempPrefix+"fresh", "application/octet-stream", []byte("x"))
	srv.SetModified(fresh, time.Now())
	if _, err := DriveDest(c, root).Put(context.Background(), "new.jpg", strings.NewReader("x")); err != nil {
		t.Fatal(err)
	}
	kids := strings.Join(srv.Children(root), ",")
	if strings.Contains(kids, tempPrefix+"old") {
		t.Error("a day-old temp file was not removed")
	}
	if !strings.Contains(kids, tempPrefix+"fresh") {
		t.Error("a fresh temp file (maybe another copy's) was removed")
	}
}

// Like LocalDest, a Drive folder is swept once per run, however many copies
// go into it.
func TestDriveSweepsEachFolderOncePerRun(t *testing.T) {
	srv, c, root := newDrive(t)
	if _, err := DriveDest(c, root).Put(context.Background(), "first.jpg", strings.NewReader("x")); err != nil {
		t.Fatal(err)
	}
	old := srv.AddFile(root, tempPrefix+"later", "application/octet-stream", []byte("x"))
	srv.SetModified(old, time.Now().Add(-25*time.Hour))
	if _, err := DriveDest(c, root).Put(context.Background(), "second.jpg", strings.NewReader("x")); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(strings.Join(srv.Children(root), ","), tempPrefix+"later") {
		t.Error("the folder was swept a second time")
	}
}
