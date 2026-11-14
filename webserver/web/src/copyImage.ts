// Copies a photo, a video's current frame, or a region of either to the
// clipboard as a PNG. The pixels go through an in-memory canvas straight to
// the clipboard; nothing is written to storage or downloaded.

import type { Rect } from './viewerSelect'

/** The media's own size in pixels, or 0×0 while it is still loading. */
export function naturalSize(el: HTMLImageElement | HTMLVideoElement): { width: number; height: number } {
  return el instanceof HTMLVideoElement
    ? { width: el.videoWidth, height: el.videoHeight }
    : { width: el.naturalWidth, height: el.naturalHeight }
}

/**
 * Must be called straight from the click or key press: the clipboard write
 * starts before the PNG is encoded, with a promise for it, which is what lets
 * Safari count the copy as part of the user's gesture.
 */
export function copyImage(el: HTMLImageElement | HTMLVideoElement, region?: Rect | null): Promise<void> {
  if (!window.isSecureContext) {
    return Promise.reject(new Error('Copying needs a secure (HTTPS) connection'))
  }
  if (!navigator.clipboard?.write || typeof ClipboardItem === 'undefined') {
    return Promise.reject(new Error('This browser cannot copy pictures'))
  }
  const size = naturalSize(el)
  const ready = el instanceof HTMLVideoElement ? el.readyState >= HTMLMediaElement.HAVE_CURRENT_DATA : el.complete
  if (!ready || size.width === 0 || size.height === 0) {
    return Promise.reject(new Error('Still loading'))
  }
  const r = region ?? { x: 0, y: 0, width: size.width, height: size.height }

  const canvas = document.createElement('canvas')
  canvas.width = r.width
  canvas.height = r.height
  const ctx = canvas.getContext('2d')
  if (!ctx) return Promise.reject(new Error('Could not copy the picture'))
  ctx.drawImage(el, r.x, r.y, r.width, r.height, 0, 0, r.width, r.height)

  const png = new Promise<Blob>((resolve, reject) => {
    try {
      canvas.toBlob((blob) => {
        // Safari gives up on canvases past its size limit with no blob.
        if (blob) resolve(blob)
        else reject(new Error('The picture is too large to copy'))
      }, 'image/png')
    } catch {
      reject(new Error('Could not copy the picture'))
    }
  })
  return navigator.clipboard.write([new ClipboardItem({ 'image/png': png })]).catch(async (err: unknown) => {
    // A failed encode surfaces as a vaguer clipboard error; report the cause.
    await png
    if (err instanceof DOMException && err.name === 'NotAllowedError') {
      throw new Error('The browser did not allow copying')
    }
    throw err instanceof Error ? err : new Error('Could not copy the picture')
  })
}
