import { describe, expect, it } from 'vitest'
import { pictureRect, rectBetween, toSource, toStage } from './viewerSelect'
import { FIT } from './viewerZoom'

// A 400×300 layout box at (100, 50) in the stage.
const box = { x: 100, y: 50, width: 400, height: 300 }

describe('viewer selection', () => {
  it('fills the box when the aspect matches', () => {
    expect(pictureRect(box, FIT, { width: 4000, height: 3000 })).toEqual(box)
  })

  it('letterboxes a wider picture top and bottom', () => {
    // 1920×1080 in 400×300: 400×225, 37.5px bars.
    expect(pictureRect(box, FIT, { width: 1920, height: 1080 })).toEqual({ x: 100, y: 87.5, width: 400, height: 225 })
  })

  it('pillarboxes a taller picture left and right', () => {
    // 1000×1000 in 400×300: 300×300, 50px bars.
    expect(pictureRect(box, FIT, { width: 1000, height: 1000 })).toEqual({ x: 150, y: 50, width: 300, height: 300 })
  })

  it('scales about the box centre and then pans', () => {
    // Centre (300, 200); ×2 makes 800×600 from (-100, -100), then +30, -20.
    const r = pictureRect(box, { scale: 2, x: 30, y: -20 }, { width: 4000, height: 3000 })
    expect(r).toEqual({ x: -70, y: -120, width: 800, height: 600 })
  })

  it('normalises a drag in any direction', () => {
    expect(rectBetween({ x: 50, y: 80 }, { x: 10, y: 20 })).toEqual({ x: 10, y: 20, width: 40, height: 60 })
  })

  it('maps a stage rectangle to source pixels', () => {
    const natural = { width: 4000, height: 3000 }
    const pic = pictureRect(box, FIT, natural)
    // 10 source px per stage px.
    expect(toSource({ x: 150, y: 100, width: 100, height: 50 }, pic, natural)).toEqual({
      x: 500,
      y: 500,
      width: 1000,
      height: 500,
    })
  })

  it('maps through zoom, pan and letterboxing', () => {
    const natural = { width: 1920, height: 1080 }
    const pic = pictureRect(box, { scale: 2, x: 30, y: -20 }, natural)
    // 800×450 at (-70, -45): 2.4 source px per stage px.
    expect(pic).toEqual({ x: -70, y: -45, width: 800, height: 450 })
    expect(toSource({ x: 130, y: 105, width: 100, height: 50 }, pic, natural)).toEqual({
      x: 480,
      y: 360,
      width: 240,
      height: 120,
    })
  })

  it('cuts a selection to the picture', () => {
    const natural = { width: 1920, height: 1080 }
    const pic = pictureRect(box, FIT, natural)
    // Starts in the left margin and the top bar, ends past the far corner.
    expect(toSource({ x: 0, y: 0, width: 1000, height: 1000 }, pic, natural)).toEqual({
      x: 0,
      y: 0,
      width: 1920,
      height: 1080,
    })
  })

  it('rounds outwards to whole pixels', () => {
    const natural = { width: 1000, height: 750 }
    const pic = pictureRect(box, FIT, natural)
    // 2.5 source px per stage px: 1.2..2.6 is 3..6.5, so 3..7.
    expect(toSource({ x: 101.2, y: 51.2, width: 1.4, height: 1.4 }, pic, natural)).toEqual({
      x: 3,
      y: 3,
      width: 4,
      height: 4,
    })
  })

  it('ignores a click and a drag outside the picture', () => {
    const natural = { width: 1920, height: 1080 }
    const pic = pictureRect(box, FIT, natural)
    expect(toSource({ x: 200, y: 200, width: 0, height: 0 }, pic, natural)).toBeNull()
    expect(toSource({ x: 120, y: 55, width: 200, height: 20 }, pic, natural)).toBeNull()
  })

  it('draws a source rectangle back where it was selected', () => {
    const natural = { width: 1920, height: 1080 }
    const pic = pictureRect(box, { scale: 2, x: 30, y: -20 }, natural)
    expect(toStage({ x: 480, y: 360, width: 240, height: 120 }, pic, natural)).toEqual({
      x: 130,
      y: 105,
      width: 100,
      height: 50,
    })
  })
})
