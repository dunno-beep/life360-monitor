package com.synci.app;

import android.content.ContentValues;
import android.content.Context;
import android.net.Uri;
import android.os.Build;
import android.os.Environment;
import android.provider.MediaStore;
import android.util.Base64;

import java.io.File;
import java.io.FileOutputStream;
import java.io.OutputStream;

public final class Saver {
    private Saver() {}

    public static Uri save(Context ctx, String name, byte[] bytes, String mime, String sub) {
        try {
            String safe = safeName(name, "file");
            String folder = safeName(sub, "exports");
            if (Build.VERSION.SDK_INT >= 29) {
                ContentValues cv = new ContentValues();
                cv.put(MediaStore.MediaColumns.DISPLAY_NAME, safe);
                cv.put(MediaStore.MediaColumns.MIME_TYPE, mime);
                cv.put(MediaStore.MediaColumns.RELATIVE_PATH,
                        Environment.DIRECTORY_DOWNLOADS + "/" + folder);
                Uri uri = ctx.getContentResolver().insert(
                        MediaStore.Downloads.EXTERNAL_CONTENT_URI, cv);
                if (uri == null) return null;
                OutputStream out = ctx.getContentResolver().openOutputStream(uri);
                if (out == null) return null;
                try {
                    out.write(bytes);
                    out.flush();
                } finally {
                    out.close();
                }
                return uri;
            } else {
                File dir = new File(Environment.getExternalStoragePublicDirectory(
                        Environment.DIRECTORY_DOWNLOADS), folder);
                if (!dir.exists() && !dir.mkdirs() && !dir.isDirectory()) return null;
                File f = new File(dir, safe);
                FileOutputStream fos = new FileOutputStream(f);
                try {
                    fos.write(bytes);
                    fos.flush();
                } finally {
                    fos.close();
                }
                return Uri.fromFile(f);
            }
        } catch (Exception e) {
            return null;
        }
    }

    public static String safeName(String name, String fallback) {
        String base = name == null ? "" : name;
        int slash = Math.max(base.lastIndexOf('/'), base.lastIndexOf('\\'));
        if (slash >= 0) base = base.substring(slash + 1);
        base = base.trim();
        StringBuilder sb = new StringBuilder(base.length());
        for (int i = 0; i < base.length(); i++) {
            char c = base.charAt(i);
            boolean keep = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')
                    || (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-';
            sb.append(keep ? c : '_');
        }
        String cleaned = sb.toString();
        if (cleaned.isEmpty() || cleaned.equals(".")) {
            cleaned = fallback == null ? "" : fallback;
            int fs = Math.max(cleaned.lastIndexOf('/'), cleaned.lastIndexOf('\\'));
            if (fs >= 0) cleaned = cleaned.substring(fs + 1);
            StringBuilder fb = new StringBuilder(cleaned.length());
            for (int i = 0; i < cleaned.length(); i++) {
                char c = cleaned.charAt(i);
                boolean keep = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')
                        || (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-';
                fb.append(keep ? c : '_');
            }
            cleaned = fb.toString().trim();
            if (cleaned.isEmpty() || cleaned.equals(".")) cleaned = "file";
        }
        if (cleaned.length() > 120) {
            int dot = cleaned.lastIndexOf('.');
            String ext = (dot > 0 && dot < cleaned.length() - 1) ? cleaned.substring(dot) : "";
            if (ext.length() >= 120) {
                cleaned = cleaned.substring(0, 120);
            } else {
                int keep = 120 - ext.length();
                cleaned = cleaned.substring(0, keep) + ext;
            }
        }
        return cleaned.replace('/', '_').replace('\\', '_');
    }

    public static boolean writeB64(Context ctx, String name, String b64, String mime, String sub) {
        try {
            byte[] bytes = Base64.decode(b64, Base64.DEFAULT);
            return save(ctx, name, bytes, mime, sub) != null;
        } catch (Exception e) {
            return false;
        }
    }
}
