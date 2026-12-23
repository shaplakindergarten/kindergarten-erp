// src/components/PhotoUpload.tsx
"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import { Camera, Check, ImagePlus, Loader2 } from "lucide-react";
import { Button } from "@/components/ui/button";
import { createClient } from "@/lib/supabase/client";

type PhotoUploadProps = {
  value?: string | null;
  onChange: (url: string) => void;
  bucket: string;
  folder?: string;
  maxSizeMB?: number;
  allowedTypes?: string[];
  disabled?: boolean;
  label?: string;
};

const DEFAULT_TYPES = ["image/jpeg", "image/png", "image/jpg"];
const MAX_DIMENSION = 1200;
const JPEG_QUALITY = 0.8;

type Stage = "idle" | "camera" | "preview" | "uploading" | "done";

function canvasToBlob(canvas: HTMLCanvasElement): Promise<Blob> {
  return new Promise((resolve, reject) => {
    canvas.toBlob(
      (blob) => (blob ? resolve(blob) : reject(new Error("Could not encode image"))),
      "image/jpeg",
      JPEG_QUALITY
    );
  });
}

async function resizeCanvas(canvas: HTMLCanvasElement): Promise<Blob> {
  const scale = Math.min(1, MAX_DIMENSION / Math.max(canvas.width, canvas.height));
  if (scale >= 1) return canvasToBlob(canvas);
  const next = document.createElement("canvas");
  next.width = Math.round(canvas.width * scale);
  next.height = Math.round(canvas.height * scale);
  const ctx = next.getContext("2d");
  if (!ctx) return canvasToBlob(canvas);
  ctx.drawImage(canvas, 0, 0, next.width, next.height);
  return canvasToBlob(next);
}

async function fileToJpeg(file: File): Promise<Blob> {
  const bitmap = await createImageBitmap(file);
  try {
    const canvas = document.createElement("canvas");
    canvas.width = bitmap.width;
    canvas.height = bitmap.height;
    const ctx = canvas.getContext("2d");
    if (!ctx) throw new Error("Canvas not supported");
    ctx.drawImage(bitmap, 0, 0);
    return resizeCanvas(canvas);
  } finally {
    bitmap.close?.();
  }
}

export function PhotoUpload({
  value,
  onChange,
  bucket,
  folder = "",
  maxSizeMB = 2,
  allowedTypes = DEFAULT_TYPES,
  disabled = false,
  label,
}: PhotoUploadProps) {
  const [stage, setStage] = useState<Stage>("idle");
  const [previewUrl, setPreviewUrl] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [facingMode, setFacingMode] = useState<"user" | "environment">("user");
  const initialValue = value ?? null;
  const [url, setUrl] = useState<string | null>(initialValue);
  const [prevValue, setPrevValue] = useState<string | null>(initialValue);
  if (initialValue !== prevValue) {
    setPrevValue(initialValue);
    setUrl(initialValue);
    if (initialValue === null) setStage("idle");
  }

  const fileInputRef = useRef<HTMLInputElement>(null);
  const videoRef = useRef<HTMLVideoElement>(null);
  const streamRef = useRef<MediaStream | null>(null);
  const previewObjectUrlRef = useRef<string | null>(null);
  const selectedFileRef = useRef<File | null>(null);

  const stopCamera = useCallback(() => {
    streamRef.current?.getTracks().forEach((track) => track.stop());
    streamRef.current = null;
  }, []);

  useEffect(() => {
    return () => {
      stopCamera();
      if (previewObjectUrlRef.current) URL.revokeObjectURL(previewObjectUrlRef.current);
    };
  }, [stopCamera]);

  const clearPreview = useCallback(() => {
    if (previewObjectUrlRef.current) {
      URL.revokeObjectURL(previewObjectUrlRef.current);
      previewObjectUrlRef.current = null;
    }
    setPreviewUrl(null);
  }, []);

  const startCamera = useCallback(
    async (facing: "user" | "environment" = facingMode) => {
      if (disabled) return;
      setError(null);
      if (!navigator.mediaDevices?.getUserMedia) {
        setError("Camera is not available. You can upload a file instead.");
        setStage("idle");
        return;
      }
      try {
        stopCamera();
        const stream = await navigator.mediaDevices.getUserMedia({
          video: { facingMode: { ideal: facing }, width: { ideal: 1280 }, height: { ideal: 720 } },
          audio: false,
        });
        streamRef.current = stream;
        setStage("camera");
        setTimeout(() => {
          const video = videoRef.current;
          if (video && stream.active) {
            video.srcObject = stream;
            video.play().catch(() => {});
          }
        }, 0);
      } catch (err) {
        stopCamera();
        setStage("idle");
        setError(
          err instanceof Error && err.name === "NotAllowedError"
            ? "Camera permission denied. You can upload a file instead."
            : "Camera unavailable. You can upload a file instead."
        );
      }
    },
    [disabled, facingMode, stopCamera]
  );

  const closeCamera = useCallback(() => {
    stopCamera();
    setStage("idle");
  }, [stopCamera]);

  const prepareFile = useCallback(
    async (file: File) => {
      setError(null);
      if (!allowedTypes.includes(file.type)) {
        setError("Only JPG, PNG files are allowed");
        return;
      }
      if (file.size > maxSizeMB * 1024 * 1024) {
        setError(`Photo size must be less than ${maxSizeMB}MB`);
        return;
      }
      try {
        const blob = await fileToJpeg(file);
        const processed = new File([blob], `photo-${Date.now()}.jpg`, { type: "image/jpeg" });
        selectedFileRef.current = processed;
        clearPreview();
        const objectUrl = URL.createObjectURL(processed);
        previewObjectUrlRef.current = objectUrl;
        setPreviewUrl(objectUrl);
        setStage("preview");
      } catch {
        setError("Could not process the image. Please try another file.");
      }
    },
    [allowedTypes, clearPreview, maxSizeMB]
  );

  const onFileChange = useCallback(
    (e: React.ChangeEvent<HTMLInputElement>) => {
      const file = e.target.files?.[0];
      if (fileInputRef.current) fileInputRef.current.value = "";
      if (file) void prepareFile(file);
    },
    [prepareFile]
  );

  const onDrop = useCallback(
    (e: React.DragEvent) => {
      e.preventDefault();
      const file = e.dataTransfer.files?.[0];
      if (file) void prepareFile(file);
    },
    [prepareFile]
  );

  const onCapture = useCallback(async () => {
    const video = videoRef.current;
    if (!video || video.readyState < 2) return;
    try {
      const canvas = document.createElement("canvas");
      canvas.width = video.videoWidth;
      canvas.height = video.videoHeight;
      const ctx = canvas.getContext("2d");
      if (!ctx) throw new Error("Canvas not supported");
      ctx.drawImage(video, 0, 0);
      const blob = await resizeCanvas(canvas);
      const processed = new File([blob], `photo-${Date.now()}.jpg`, { type: "image/jpeg" });
      selectedFileRef.current = processed;
      clearPreview();
      const objectUrl = URL.createObjectURL(processed);
      previewObjectUrlRef.current = objectUrl;
      setPreviewUrl(objectUrl);
      setStage("preview");
      stopCamera();
    } catch {
      setError("Could not capture the photo. Please try again.");
    }
  }, [clearPreview, stopCamera]);

  const upload = useCallback(async () => {
    const file = selectedFileRef.current;
    if (!file || disabled) return;
    setBusy(true);
    setError(null);
    setStage("uploading");
    try {
      const supabase = createClient();
      const fileName = `${Date.now()}-${Math.random().toString(36).slice(2, 8)}.jpg`;
      const path = `${folder}${fileName}`;
      const { error: uploadError } = await supabase.storage
        .from(bucket)
        .upload(path, file, { upsert: true });
      if (uploadError) throw uploadError;

      const { data } = supabase.storage.from(bucket).getPublicUrl(path);
      setUrl(data.publicUrl);
      onChange(data.publicUrl);
      clearPreview();
      setStage("done");
    } catch (err) {
      setError(err instanceof Error ? err.message : "Upload failed. Please try again.");
      setStage("preview");
    } finally {
      setBusy(false);
    }
  }, [bucket, clearPreview, disabled, folder, onChange]);

  const reset = useCallback(() => {
    clearPreview();
    setStage("idle");
  }, [clearPreview]);

  const toggleFacing = useCallback(() => {
    const next = facingMode === "user" ? "environment" : "user";
    setFacingMode(next);
    stopCamera();
    void startCamera(next);
  }, [facingMode, startCamera, stopCamera]);

  return (
    <div className="space-y-3">
      {label && <p className="text-xs sm:text-sm text-gray-600 dark:text-gray-400">{label}</p>}

      {stage === "camera" ? (
        <div className="space-y-3">
          <video
            ref={videoRef}
            className="w-full rounded-lg border border-gray-300 bg-black dark:border-gray-600"
            autoPlay
            playsInline
            muted
          />
          <div className="flex flex-wrap gap-2">
            <Button type="button" onClick={onCapture} disabled={busy}>
              Capture
            </Button>
            <Button type="button" variant="outline" onClick={closeCamera}>
              Cancel
            </Button>
            <Button type="button" variant="ghost" onClick={toggleFacing}>
              <Camera className="h-4 w-4 mr-2" />
              {facingMode === "user" ? "Front" : "Rear"}
            </Button>
          </div>
        </div>
      ) : stage === "preview" || stage === "uploading" || stage === "done" ? (
        <div className="space-y-3">
          <div className="relative mx-auto h-40 w-40">
            <img
              src={url ?? previewUrl!}
              alt="Preview"
              className="h-full w-full rounded-full border border-gray-300 object-cover dark:border-gray-600"
            />
            {stage === "done" && (
              <span className="absolute -bottom-1 -right-1 flex h-6 w-6 items-center justify-center rounded-full bg-green-600 text-white">
                <Check className="h-4 w-4" />
              </span>
            )}
          </div>
          {stage === "uploading" ? (
            <div className="flex items-center justify-center gap-2 text-sm text-gray-500 dark:text-gray-400">
              <Loader2 className="h-4 w-4 animate-spin" /> Uploading...
            </div>
          ) : (
            <div className="flex flex-wrap justify-center gap-2">
              {stage === "preview" ? (
                <Button type="button" onClick={upload} disabled={busy}>
                  Use this photo
                </Button>
              ) : (
                <Button type="button" onClick={reset}>
                  Change
                </Button>
              )}
              <Button type="button" variant="outline" onClick={reset}>
                Change
              </Button>
            </div>
          )}
        </div>
      ) : (
        <div className="space-y-3">
          {url && (
            <div className="flex items-center gap-3">
              <img src={url} alt="Current" className="h-14 w-14 rounded-full border border-gray-300 object-cover dark:border-gray-600" />
              <span className="text-xs text-gray-500 dark:text-gray-400">Current photo</span>
            </div>
          )}
          <div
            role="button"
            tabIndex={0}
            onClick={() => {
              if (!disabled) fileInputRef.current?.click();
            }}
            onKeyDown={(e) => {
              if (e.key === "Enter" || e.key === " ") {
                e.preventDefault();
                if (!disabled) fileInputRef.current?.click();
              }
            }}
            onDrop={onDrop}
            onDragOver={(e) => e.preventDefault()}
            className={`flex cursor-pointer flex-col items-center justify-center rounded-xl border-2 border-dashed p-6 text-center transition-colors hover:bg-accent/50 ${
              error ? "border-red-500 bg-red-50" : "border-border"
            }`}
          >
            <ImagePlus className="mb-2 h-8 w-8 text-muted-foreground" />
            <p className="text-sm font-medium">Click to upload or drag a file</p>
            <p className="mt-1 text-xs text-muted-foreground">JPG, PNG (max {maxSizeMB}MB)</p>
            <Button
              type="button"
              variant="outline"
              size="sm"
              className="mt-3"
              disabled={disabled}
              onClick={(e) => {
                e.stopPropagation();
                void startCamera();
              }}
            >
              <Camera className="mr-2 h-4 w-4" />
              Use camera
            </Button>
          </div>
        </div>
      )}

      <input
        ref={fileInputRef}
        type="file"
        accept={allowedTypes.join(",")}
        className="hidden"
        onChange={onFileChange}
        disabled={disabled || busy}
      />

      {error && <p className="text-xs text-red-600 dark:text-red-400">{error}</p>}
      {url && stage === "idle" && (
        <p className="text-xs text-gray-500 dark:text-gray-400">Current photo saved</p>
      )}
    </div>
  );
}

export default PhotoUpload;