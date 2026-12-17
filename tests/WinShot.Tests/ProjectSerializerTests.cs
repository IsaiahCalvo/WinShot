using System.IO.Compression;
using System.IO;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using WinShot.Editor;
using Xunit;
using SD = System.Drawing;

namespace WinShot.Tests;

public class ProjectSerializerTests
{
    [Theory]
    [InlineData(".png")]
    [InlineData(".webp")]
    public void SavedPixelsSurviveEditorImport(string extension)
    {
        const int width = 8203, height = 35;
        using var image = new SD.Bitmap(width, height);
        var expected = new int[width * height];
        var random = new Random(913);
        // Two long runs cross the VP8L repeat limit. Random rows force multiple PNG chunks.
        random.NextBytes(System.Runtime.InteropServices.MemoryMarshal.AsBytes(expected.AsSpan()));
        Array.Fill(expected, 0x30ffed11, 0, 4098);
        Array.Fill(expected, 0x7f19f3ae, 4098, width - 4098);
        var bits = image.LockBits(new SD.Rectangle(SD.Point.Empty, image.Size),
            SD.Imaging.ImageLockMode.WriteOnly, SD.Imaging.PixelFormat.Format32bppArgb);
        try
        {
            for (int y = 0; y < height; y++)
                System.Runtime.InteropServices.Marshal.Copy(expected, y * width, bits.Scan0 + bits.Stride * y, width);
        }
        finally { image.UnlockBits(bits); }

        var path = Path.Combine(Path.GetTempPath(), Guid.NewGuid() + extension);
        try
        {
            if (extension == ".png") Core.ImageSaver.SaveFastPng(image, path);
            else Core.ImageSaver.Save(image, path);

            void Check(BitmapSource? source)
            {
                Assert.NotNull(source);
                Assert.True(source.IsFrozen);
                Assert.Equal((width, height), (source.PixelWidth, source.PixelHeight));
                if (source.Format != PixelFormats.Bgra32)
                    source = new FormatConvertedBitmap(source, PixelFormats.Bgra32, null, 0);
                var actual = new int[expected.Length];
                source.CopyPixels(actual, width * 4, 0);
                Assert.Equal(expected, actual);
            }

            if (extension == ".webp")
            {
                using var stream = File.OpenRead(path);
                Check(Core.LosslessWebp.TryRead(stream));
            }
            Check(ProjectSerializer.LoadImageFile(path));
        }
        finally { File.Delete(path); }
    }

    [Fact]
    public void CreateElement_RestoresDoubleArrowAndLetterStepStyles()
    {
        Exception? failure = null;
        var thread = new Thread(() =>
        {
            try
            {
                var arrow = Assert.IsType<System.Windows.Shapes.Path>(ProjectSerializer.CreateElement(
                    new AnnotationData
                    {
                        Type = AnnotationData.TypeArrow,
                        Points = new[] { new[] { 0d, 0d }, new[] { 100d, 0d } },
                        Color = "#FFFF453A",
                        Thickness = 4,
                        Style = ArrowStyle.Double.ToString(),
                    }, Array.Empty<BitmapSource>()));
                var geometry = Assert.IsType<PathGeometry>(arrow.Data);
                Assert.Equal(3, geometry.Figures.Count); // shaft plus a head at both ends

                var step = Assert.IsType<System.Windows.Controls.Grid>(ProjectSerializer.CreateElement(
                    new AnnotationData
                    {
                        Type = AnnotationData.TypeStep,
                        Points = new[] { new[] { 10d, 20d } },
                        Number = 1,
                        Color = "#FF34C759",
                        Thickness = 4,
                        Style = "Letter",
                    }, Array.Empty<BitmapSource>()));
                var caption = Assert.IsType<System.Windows.Controls.TextBlock>(step.Children[1]);
                Assert.Equal("A", caption.Text);
            }
            catch (Exception ex)
            {
                failure = ex;
            }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();

        Assert.Null(failure);
    }

    /// <summary>
    /// A polygon / polyline round-trips its vertex run, its border style and its cloud Bump —
    /// and rehydrates into a real element. The type strings are LOWERCASE on purpose: Survey
    /// and the app's PDF importer both emit them that way, so a drawn shape and an imported one
    /// are one code path.
    /// </summary>
    [Fact]
    public void SaveAndLoad_PreservesPolygonAndPolylineRuns()
    {
        string dir = Path.Combine(Path.GetTempPath(), $"winshot-poly-project-{Guid.NewGuid():N}");
        Directory.CreateDirectory(dir);
        string path = Path.Combine(dir, "poly.winshot");
        try
        {
            using var source = new SD.Bitmap(4, 3);
            var doc = new ProjectDocument
            {
                Annotations =
                {
                    new AnnotationData
                    {
                        Type = AnnotationData.TypePolygon,
                        Points = new[] { new[] { 10d, 10d }, new[] { 90d, 10d }, new[] { 50d, 80d } },
                        Color = "#FF34C759", Thickness = 3,
                        LineStyle = "cloud", CloudIntensity = 5,
                    },
                    new AnnotationData
                    {
                        Type = AnnotationData.TypePolyline,
                        Points = new[] { new[] { 0d, 0d }, new[] { 20d, 40d }, new[] { 60d, 5d } },
                        Color = "#FFFF3B30", Thickness = 2, LineStyle = "dashed",
                    },
                },
            };

            ProjectSerializer.Save(path, source, doc, Array.Empty<BitmapSource>());
            var loaded = ProjectSerializer.Load(path);
            using var loadedSource = loaded.Source;
            var polygon = loaded.Doc.Annotations[0];
            var polyline = loaded.Doc.Annotations[1];

            Assert.Equal("polygon", polygon.Type);
            Assert.Equal("polyline", polyline.Type);
            Assert.Equal(3, polygon.Points!.Length);
            Assert.Equal(new[] { 50d, 80d }, polygon.Points[2]);
            Assert.Equal("cloud", polygon.LineStyle);
            Assert.Equal(5, polygon.CloudIntensity);
            Assert.Equal("dashed", polyline.LineStyle);

            // And both rebuild into live elements rather than throwing on an unknown type.
            Exception? failure = null;
            var thread = new Thread(() =>
            {
                try
                {
                    foreach (var a in new[] { polygon, polyline })
                    {
                        var el = ProjectSerializer.CreateElement(a, Array.Empty<BitmapSource>());
                        var shape = Assert.IsType<System.Windows.Shapes.Path>(el);
                        Assert.NotNull(shape.Data);
                    }
                }
                catch (Exception ex) { failure = ex; }
            });
            thread.SetApartmentState(ApartmentState.STA);
            thread.Start();
            thread.Join();
            Assert.Null(failure);
        }
        finally
        {
            if (Directory.Exists(dir)) Directory.Delete(dir, recursive: true);
        }
    }

    /// <summary>
    /// A counter's SERIES has to survive a save/load or the counts split apart on reopen:
    /// numbering is derived from seriesId + createdAt + seriesStart, so losing any of the three
    /// renumbers the whole document. Also covers the legacy shape — a pin with no seriesId
    /// reads back as null rather than as some invented id.
    /// </summary>
    [Fact]
    public void SaveAndLoad_PreservesCounterSeriesIdentity()
    {
        string dir = Path.Combine(Path.GetTempPath(), $"winshot-series-project-{Guid.NewGuid():N}");
        Directory.CreateDirectory(dir);
        string path = Path.Combine(dir, "series.winshot");
        try
        {
            using var source = new SD.Bitmap(4, 3);
            var doc = new ProjectDocument
            {
                Annotations =
                {
                    new AnnotationData
                    {
                        Type = AnnotationData.TypeStep,
                        Points = new[] { new[] { 1d, 1d } },
                        Number = 5, CreatedAt = 1700, SeriesId = "series-a", SeriesStart = 5,
                        Color = "#FFEF4444", Thickness = 4,
                    },
                    new AnnotationData
                    {
                        Type = AnnotationData.TypeStep,
                        Points = new[] { new[] { 2d, 2d } },
                        Number = 6, CreatedAt = 1800, SeriesId = "series-a", SeriesStart = 5,
                        Color = "#FFEF4444", Thickness = 4,
                    },
                    new AnnotationData
                    {
                        Type = AnnotationData.TypeStep,
                        Points = new[] { new[] { 3d, 3d } },
                        Number = 1, CreatedAt = 1900,
                        Color = "#FF00FF00", Thickness = 4,
                    },
                },
            };

            ProjectSerializer.Save(path, source, doc, Array.Empty<BitmapSource>());
            var loaded = ProjectSerializer.Load(path);
            using var loadedSource = loaded.Source;
            var pins = loaded.Doc.Annotations;

            Assert.Equal("series-a", pins[0].SeriesId);
            Assert.Equal("series-a", pins[1].SeriesId);
            Assert.Equal(5, pins[0].SeriesStart);
            Assert.Equal(new long?[] { 1700, 1800, 1900 }, pins.Select(p => p.CreatedAt).ToArray());
            Assert.Null(pins[2].SeriesId);   // legacy pin stays legacy

            // And the reloaded pins renumber to exactly what was saved.
            CounterSeries.Renumber(pins);
            Assert.Equal(new int?[] { 5, 6, 1 }, pins.Select(p => p.Number).ToArray());
        }
        finally
        {
            if (Directory.Exists(dir)) Directory.Delete(dir, recursive: true);
        }
    }

    [Fact]
    public void SaveAndLoad_PreservesArrowAndLetterStepStyleMetadata()
    {
        string dir = Path.Combine(Path.GetTempPath(), $"winshot-style-project-{Guid.NewGuid():N}");
        Directory.CreateDirectory(dir);
        string path = Path.Combine(dir, "styles.winshot");
        try
        {
            using var source = new SD.Bitmap(4, 3);
            var doc = new ProjectDocument
            {
                Annotations =
                {
                    new AnnotationData
                    {
                        Type = AnnotationData.TypeArrow,
                        Points = new[] { new[] { 0d, 0d }, new[] { 3d, 2d } },
                        Color = "#FFFF453A",
                        Thickness = 4,
                        Style = ArrowStyle.Thin.ToString(),
                    },
                    new AnnotationData
                    {
                        Type = AnnotationData.TypeStep,
                        Points = new[] { new[] { 1d, 1d } },
                        Number = 2,
                        Color = "#FF34C759",
                        Thickness = 4,
                        Style = "Letter",
                    },
                },
            };

            ProjectSerializer.Save(path, source, doc, Array.Empty<BitmapSource>());
            var loaded = ProjectSerializer.Load(path);
            using var loadedSource = loaded.Source;
            Assert.Equal("Thin", loaded.Doc.Annotations[0].Style);
            Assert.Equal("Letter", loaded.Doc.Annotations[1].Style);
        }
        finally
        {
            if (Directory.Exists(dir)) Directory.Delete(dir, recursive: true);
        }
    }

    [Fact]
    public void SaveAndLoad_RoundTripsSurveyDrawShapeTextMetadata()
    {
        string dir = Path.Combine(Path.GetTempPath(), $"winshot-survey-style-{Guid.NewGuid():N}");
        Directory.CreateDirectory(dir);
        string path = Path.Combine(dir, "survey.winshot");
        try
        {
            using var source = new SD.Bitmap(8, 6);
            var doc = new ProjectDocument
            {
                Annotations =
                {
                    new AnnotationData
                    {
                        Type = AnnotationData.TypeArrow,
                        Points = new[] { new[] { 0d, 0d }, new[] { 6d, 2d } },
                        Color = "#FFFF0000",
                        Thickness = 3,
                        Head = "vShape",
                        LineStyle = "dashed",
                    },
                    new AnnotationData
                    {
                        Type = AnnotationData.TypeRectangle,
                        Rect = new[] { 1d, 1d, 4d, 3d },
                        Color = "#FF00FF00",
                        FillColor = "#400000FF",
                        Thickness = 2,
                        Fill = "Solid",
                        LineStyle = "dotted",
                    },
                    AnnotationData.ForCallout(
                        CalloutLayout.FromDrag(new Point(0, 0), new Point(3, 2)),
                        "hello", Color.FromRgb(255, 0, 0), Color.FromArgb(0, 255, 255, 255),
                        2, ArrowheadStyle.OpenCircle, LineBorderStyle.Solid, 16),
                },
            };

            ProjectSerializer.Save(path, source, doc, Array.Empty<BitmapSource>());
            var loaded = ProjectSerializer.Load(path);
            using var loadedSource = loaded.Source;
            Assert.Equal("vShape", loaded.Doc.Annotations[0].Head);
            Assert.Equal("dashed", loaded.Doc.Annotations[0].LineStyle);
            Assert.Equal("#400000FF", loaded.Doc.Annotations[1].FillColor);
            Assert.Equal("dotted", loaded.Doc.Annotations[1].LineStyle);
            Assert.Equal(AnnotationData.TypeCallout, loaded.Doc.Annotations[2].Type);
            Assert.Equal("hello", loaded.Doc.Annotations[2].Text);
            Assert.Equal("openCircle", loaded.Doc.Annotations[2].Head);
        }
        finally
        {
            if (Directory.Exists(dir)) Directory.Delete(dir, recursive: true);
        }
    }

    [Fact]
    public void CreateElement_RebuildsSurveyArrowheadAndCallout()
    {
        Exception? failure = null;
        var thread = new Thread(() =>
        {
            try
            {
                var arrow = Assert.IsType<System.Windows.Shapes.Path>(ProjectSerializer.CreateElement(
                    new AnnotationData
                    {
                        Type = AnnotationData.TypeArrow,
                        Points = new[] { new[] { 0d, 0d }, new[] { 80d, 0d } },
                        Color = "#FFFF453A",
                        Thickness = 4,
                        Head = "openTriangle",
                        LineStyle = "dashed",
                    }, Array.Empty<BitmapSource>()));
                var geometry = Assert.IsType<PathGeometry>(arrow.Data);
                Assert.True(geometry.Figures.Count >= 2);
                // Survey strokes the non-solid heads at max(2, strokeWidth) and never dashes
                // them (lineRenderHelpers.js:110-176). WinShot emits the head as a widened
                // FILLED outline so it keeps that weight and ignores the shaft's dash.
                Assert.True(geometry.Figures[1].IsFilled);
                Assert.NotNull(arrow.StrokeDashArray);
                // Survey's [6,4] is in ABSOLUTE user units; WPF multiplies the array by
                // StrokeThickness, so at thickness 4 the stored array is [1.5, 1] and the
                // rendered dash is still 6 on / 4 off.
                Assert.Equal(new[] { 1.5d, 1d }, arrow.StrokeDashArray.ToArray());

                var callout = Assert.IsType<CalloutAnnotation>(ProjectSerializer.CreateElement(
                    AnnotationData.ForCallout(
                        CalloutLayout.FromDrag(new Point(4, 4), new Point(40, 20)),
                        "note", Color.FromRgb(30, 41, 59), Color.FromArgb(0, 255, 255, 255),
                        2, ArrowheadStyle.SolidTriangle, LineBorderStyle.Dotted, 14),
                    Array.Empty<BitmapSource>()));
                Assert.Equal("note", callout.Text);
                Assert.True(callout.Layout.Box.Width >= CalloutLayout.MinBoxWidth);
            }
            catch (Exception ex)
            {
                failure = ex;
            }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();
        Assert.Null(failure);
    }

    [Fact]
    public void SaveAndLoad_RoundTripsLineMidpointAndTextFormat()
    {
        string dir = Path.Combine(Path.GetTempPath(), $"winshot-mid-text-{Guid.NewGuid():N}");
        Directory.CreateDirectory(dir);
        string path = Path.Combine(dir, "mid.winshot");
        try
        {
            using var source = new SD.Bitmap(8, 6);
            var doc = new ProjectDocument
            {
                Annotations =
                {
                    new AnnotationData
                    {
                        Type = AnnotationData.TypeLine,
                        Points = new[] { new[] { 0d, 0d }, new[] { 6d, 0d } },
                        Mid = new[] { 3d, 2d },
                        Color = "#FFFF0000",
                        Thickness = 3,
                    },
                    AnnotationData.ForText(new Point(1, 1), "Hi", TextStyle.Plain, 16,
                        Color.FromRgb(0, 0, 0), "Arial", true, true, true, false, "center"),
                    // Survey's cloud `Bump` and callout `fontColor` are per-annotation style
                    // fields, so a reload must not fall back to the 2 / border-colour defaults.
                    AnnotationData.ForShape(AnnotationData.TypeRectangle, new Rect(0, 0, 5, 4),
                        Color.FromRgb(255, 0, 0), 2, ShapeFillMode.None, null,
                        LineBorderStyle.Cloud, cloudIntensity: 7),
                    AnnotationData.ForCallout(
                        CalloutLayout.FromDrag(new Point(1, 1), new Point(3, 2)),
                        "note", Color.FromRgb(255, 0, 0), Color.FromArgb(0, 0, 0, 0), 2,
                        ArrowheadStyle.SolidTriangle, LineBorderStyle.Solid, 14, "Arial",
                        Color.FromRgb(0x1E, 0x29, 0x3B)),
                },
            };
            ProjectSerializer.Save(path, source, doc, Array.Empty<BitmapSource>());
            var loaded = ProjectSerializer.Load(path);
            using var loadedSource = loaded.Source;
            Assert.Equal(new[] { 3d, 2d }, loaded.Doc.Annotations[0].Mid);
            Assert.Equal("Arial", loaded.Doc.Annotations[1].FontFamily);
            Assert.True(loaded.Doc.Annotations[1].Bold);
            Assert.True(loaded.Doc.Annotations[1].Italic);
            Assert.True(loaded.Doc.Annotations[1].Underline);
            Assert.Equal("center", loaded.Doc.Annotations[1].Align);
            Assert.Equal(7d, loaded.Doc.Annotations[2].CloudIntensity);
            Assert.Equal("#FF1E293B", loaded.Doc.Annotations[3].FontColor);
        }
        finally
        {
            if (Directory.Exists(dir)) Directory.Delete(dir, recursive: true);
        }
    }

    [Fact]
    public void CreateElement_LineWithMidpoint_IsAQuadraticPath()
    {
        Exception? failure = null;
        var thread = new Thread(() =>
        {
            try
            {
                var line = Assert.IsType<System.Windows.Shapes.Path>(ProjectSerializer.CreateElement(
                    new AnnotationData
                    {
                        Type = AnnotationData.TypeLine,
                        Points = new[] { new[] { 0d, 0d }, new[] { 40d, 0d } },
                        Mid = new[] { 20d, 15d },
                        Color = "#FFFF0000",
                        Thickness = 2,
                    }, Array.Empty<BitmapSource>()));
                var g = Assert.IsType<PathGeometry>(line.Data);
                Assert.IsType<QuadraticBezierSegment>(g.Figures[0].Segments[0]);
            }
            catch (Exception ex) { failure = ex; }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();
        Assert.Null(failure);
    }

    [Fact]
    public void CreateElement_FreehandInk_IsAFilledOutlinePath()
    {
        Exception? failure = null;
        var thread = new Thread(() =>
        {
            try
            {
                var ink = Assert.IsType<System.Windows.Shapes.Path>(ProjectSerializer.CreateElement(
                    new AnnotationData
                    {
                        Type = AnnotationData.TypeFreehand,
                        Points = new[] { new[] { 0d, 0d }, new[] { 30d, 0d }, new[] { 30d, 10d } },
                        Color = "#FFFF0000",
                        Thickness = 6,
                    }, Array.Empty<BitmapSource>()));
                Assert.NotNull(ink.Data);
                Assert.True(ink.Data.FillContains(new Point(15, 0)));
                Assert.Equal(0, ink.StrokeThickness);
            }
            catch (Exception ex) { failure = ex; }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();
        Assert.Null(failure);
    }

    [Fact]
    public void SaveAndLoad_RoundTripsMultipleEmbeddedImages()
    {
        string dir = Path.Combine(Path.GetTempPath(), $"winshot-project-{Guid.NewGuid():N}");
        Directory.CreateDirectory(dir);
        string path = Path.Combine(dir, "multi.winshot");

        try
        {
            using var source = new SD.Bitmap(4, 3);
            var first = AnnotationData.ForImage(new Rect(1, 2, 3, 4));
            first.ImageIndex = 0;
            var second = AnnotationData.ForImage(new Rect(6, 7, 8, 9));
            second.ImageIndex = 1;
            var doc = new ProjectDocument();
            doc.Annotations.Add(first);
            doc.Annotations.Add(second);

            ProjectSerializer.Save(path, source, doc, new[]
            {
                CreateBitmapSource(2, 3, Colors.Red),
                CreateBitmapSource(5, 7, Colors.Blue),
            });

            using (var zip = ZipFile.OpenRead(path))
            {
                Assert.NotNull(zip.GetEntry("source.png"));
                Assert.NotNull(zip.GetEntry("annotations.json"));
                Assert.NotNull(zip.GetEntry("images/0.png"));
                Assert.NotNull(zip.GetEntry("images/1.png"));
            }

            var loaded = ProjectSerializer.Load(path);
            using var loadedSource = loaded.Source;

            Assert.Equal(4, loadedSource.Width);
            Assert.Equal(3, loadedSource.Height);
            Assert.Equal(2, loaded.Doc.Annotations.Count);
            Assert.Equal(new int?[] { 0, 1 }, loaded.Doc.Annotations.Select(a => a.ImageIndex).ToArray());
            Assert.Equal(2, loaded.Images.Count);
            Assert.Equal(2, loaded.Images[0].PixelWidth);
            Assert.Equal(3, loaded.Images[0].PixelHeight);
            Assert.Equal(5, loaded.Images[1].PixelWidth);
            Assert.Equal(7, loaded.Images[1].PixelHeight);
        }
        finally
        {
            if (Directory.Exists(dir))
                Directory.Delete(dir, recursive: true);
        }
    }

    private static BitmapSource CreateBitmapSource(int width, int height, Color color)
    {
        int stride = width * 4;
        byte[] pixels = new byte[stride * height];
        for (int i = 0; i < pixels.Length; i += 4)
        {
            pixels[i] = color.B;
            pixels[i + 1] = color.G;
            pixels[i + 2] = color.R;
            pixels[i + 3] = color.A;
        }

        var source = BitmapSource.Create(
            width,
            height,
            96,
            96,
            PixelFormats.Bgra32,
            null,
            pixels,
            stride);
        source.Freeze();
        return source;
    }
}
