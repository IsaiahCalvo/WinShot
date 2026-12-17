# Page-edge rules

Draw, move, resize, or turn a mark past the screenshot edge to grow the output canvas. The editor adds 16 source pixels of white margin beyond the outermost artwork on each crossed edge, rounded outward to whole pixels. Moving artwork back, deleting it, and undoing or redoing edits recompute the canvas from the artwork that remains. When the marks fit inside the image, the export has the original image dimensions.

The screenshot's top-left is the coordinate origin. Gestures may produce negative coordinates. Changing the canvas bounds leaves the source, pointer coordinates and current view transform in place. Pan and fit use the expanded canvas, and export reads the same bounds at source resolution regardless of zoom. The footer shows the current dimensions.

Selection chrome, crop guides and other editor controls stay out of exports. A rotate grip can move below the selection when the viewport cannot reach it above. Crop, OCR selection and eyedropper sampling use source coordinates. A crop that cuts through or excludes artwork asks before flattening the visible result. Undo restores the prior source and editable marks.

This replaces the November 2, 2026 rules that clipped annotation ink and stopped move, resize and turn gestures at the source edge.
