package source_test

import (
	"testing"

	"github.com/adrianm/imagethat/core/source"
)

func TestClassify(t *testing.T) {
	images := []string{
		"jpg", "jpeg", "png", "heic", "heif", "tiff", "tif",
		"bmp", "gif", "webp", "raw", "cr2", "cr3", "nef",
		"arw", "dng", "orf", "rw2", "pef", "srw", "raf",
	}
	videos := []string{"mp4", "mov", "m4v", "avi", "mkv", "webm"}
	for _, ext := range images {
		for _, name := range []string{"a." + ext, "a." + upper(ext)} {
			if k, _ := source.Classify(name); k != source.KindImage {
				t.Errorf("Classify(%q) kind = %q, want image", name, k)
			}
		}
	}
	for _, ext := range videos {
		for _, name := range []string{"a." + ext, "a." + upper(ext)} {
			if k, _ := source.Classify(name); k != source.KindVideo {
				t.Errorf("Classify(%q) kind = %q, want video", name, k)
			}
		}
	}
	if k, ct := source.Classify("a.mov"); k != source.KindVideo || ct != "video/quicktime" {
		t.Errorf("Classify(a.mov) = %q, %q", k, ct)
	}
	for name, want := range map[string]string{
		"VID_001.insv": "video/mp4", "LRV_001.LRV": "video/mp4",
	} {
		if k, ct := source.Classify(name); k != source.KindVideo || ct != want {
			t.Errorf("Classify(%q) = %q, %q, want video and %q", name, k, ct, want)
		}
	}
	if k, ct := source.Classify("IMG_001.insp"); k != source.KindImage || ct != "image/jpeg" {
		t.Errorf("Classify(IMG_001.insp) = %q, %q, want image and image/jpeg", k, ct)
	}
	if k, ct := source.Classify("a.txt"); k != source.KindOther || ct != "" {
		t.Errorf("Classify(a.txt) = %q, %q, want other and no content type", k, ct)
	}
	if k, _ := source.Classify("noext"); k != source.KindOther {
		t.Errorf("Classify(noext) = %q, want other", k)
	}
}

func upper(s string) string {
	b := []byte(s)
	for i, c := range b {
		if c >= 'a' && c <= 'z' {
			b[i] = c - 32
		}
	}
	return string(b)
}
