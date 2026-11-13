package source

import (
	"mime"
	"path"
	"strings"
)

// These lists mirror what the browser can show. Go decides which files count
// as media so every source agrees.
var (
	imageExtensions = setOf("jpg", "jpeg", "png", "heic", "heif", "tiff", "tif",
		"bmp", "gif", "webp", "raw", "cr2", "cr3", "nef",
		"arw", "dng", "orf", "rw2", "pef", "srw", "raf",
		"insp")
	videoExtensions = setOf("mp4", "mov", "m4v", "avi", "mkv", "webm",
		"insv", "lrv")
)

// contentTypes pins the types the system table may lack or vary on.
var contentTypes = map[string]string{
	"mp4": "video/mp4", "m4v": "video/x-m4v", "mov": "video/quicktime",
	"avi": "video/x-msvideo", "mkv": "video/x-matroska", "webm": "video/webm",
	"heic": "image/heic", "heif": "image/heif",
	// Insta360 files are MP4 and JPEG under their own extensions, and the
	// player refuses them unless told so.
	"insv": "video/mp4", "lrv": "video/mp4", "insp": "image/jpeg",
}

func setOf(s ...string) map[string]bool {
	m := make(map[string]bool, len(s))
	for _, v := range s {
		m[v] = true
	}
	return m
}

// Classify says whether name is an image, a video or something else, going by
// its extension (case-insensitive), and gives the MIME type when one is known.
func Classify(name string) (Kind, string) {
	ext := strings.ToLower(strings.TrimPrefix(path.Ext(name), "."))
	ct := contentTypes[ext]
	if ct == "" {
		ct = mime.TypeByExtension("." + ext)
	}
	switch {
	case imageExtensions[ext]:
		return KindImage, ct
	case videoExtensions[ext]:
		return KindVideo, ct
	}
	return KindOther, ""
}
