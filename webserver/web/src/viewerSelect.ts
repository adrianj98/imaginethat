// Where the viewer's photo or video frame sits on screen, and how a rectangle
// dragged over it maps to the media's own pixels, for copying a region.
// Stage coordinates are CSS pixels from the stage's top-left corner.

import type { Size, Zoom } from './viewerZoom'

export interface Rect {
  x: number
  y: number
  width: number
  height: number
}

/**
 * The picture's rectangle in the stage. `box` is the element's layout box
 * before the zoom transform, which scales it about its centre and then moves
 * it by the pan; object-fit: contain letterboxes the picture inside it.
 */
export function pictureRect(box: Rect, zoom: Zoom, natural: Size): Rect {
  const width = box.width * zoom.scale
  const height = box.height * zoom.scale
  const left = box.x + box.width / 2 + zoom.x - width / 2
  const top = box.y + box.height / 2 + zoom.y - height / 2
  if (natural.width <= 0 || natural.height <= 0) return { x: left, y: top, width, height }
  const fit = Math.min(width / natural.width, height / natural.height)
  const w = natural.width * fit
  const h = natural.height * fit
  return { x: left + (width - w) / 2, y: top + (height - h) / 2, width: w, height: h }
}

/** The rectangle spanned by two corners, whichever way the drag went. */
export function rectBetween(a: { x: number; y: number }, b: { x: number; y: number }): Rect {
  return {
    x: Math.min(a.x, b.x),
    y: Math.min(a.y, b.y),
    width: Math.abs(a.x - b.x),
    height: Math.abs(a.y - b.y),
  }
}

/**
 * A stage rectangle in whole source pixels, cut to the picture. Null when
 * it covers less than a pixel of it, such as a click or a drag in the margin.
 */
export function toSource(r: Rect, picture: Rect, natural: Size): Rect | null {
  if (picture.width <= 0 || picture.height <= 0) return null
  const sx = natural.width / picture.width
  const sy = natural.height / picture.height
  const clamp = (v: number, max: number) => Math.max(0, Math.min(v, max))
  const left = Math.floor(clamp((r.x - picture.x) * sx, natural.width))
  const top = Math.floor(clamp((r.y - picture.y) * sy, natural.height))
  const right = Math.ceil(clamp((r.x + r.width - picture.x) * sx, natural.width))
  const bottom = Math.ceil(clamp((r.y + r.height - picture.y) * sy, natural.height))
  if (right - left < 1 || bottom - top < 1) return null
  return { x: left, y: top, width: right - left, height: bottom - top }
}

/** A source-pixel rectangle back in stage coordinates, for drawing it. */
export function toStage(r: Rect, picture: Rect, natural: Size): Rect {
  const sx = picture.width / natural.width
  const sy = picture.height / natural.height
  return {
    x: picture.x + r.x * sx,
    y: picture.y + r.y * sy,
    width: r.width * sx,
    height: r.height * sy,
  }
}
