// SPDX-License-Identifier: Apache-2.0
package org.example.andarium.webviewprobe;

import android.content.ContentProvider;
import android.content.ContentValues;
import android.database.Cursor;
import android.database.MatrixCursor;
import android.net.Uri;
import android.os.ParcelFileDescriptor;
import android.provider.OpenableColumns;

import java.io.FileNotFoundException;
import java.io.IOException;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;

/**
 * The probe's content: URLs: a page a WebView loads (content://AUTHORITY/page.html) and a file the probe's
 * onShowFileChooser picks (upload.txt), each streamed through a pipe as a document provider would.
 */
public final class FilesProvider extends ContentProvider {
    static final String AUTHORITY = "org.example.andarium.webviewprobe.files";
    static final String PAGE = "<!DOCTYPE html><html><head><title>Content Page</title></head>"
            + "<body><p>From a content provider.</p></body></html>";
    static final String UPLOAD = "uploaded by the probe\n";

    @Override
    public boolean onCreate() {
        return true;
    }

    private static String content(Uri uri) {
        switch (String.valueOf(uri.getPath())) {
            case "/page.html":
                return PAGE;
            case "/upload.txt":
                return UPLOAD;
            default:
                return null;
        }
    }

    @Override
    public String getType(Uri uri) {
        String path = String.valueOf(uri.getPath());
        return path.endsWith(".html") ? "text/html" : path.endsWith(".txt") ? "text/plain" : null;
    }

    @Override
    public ParcelFileDescriptor openFile(Uri uri, String mode) throws FileNotFoundException {
        String text = content(uri);
        if (text == null) throw new FileNotFoundException(uri.toString());
        try {
            ParcelFileDescriptor[] pipe = ParcelFileDescriptor.createPipe();
            new Thread(() -> {
                try (OutputStream out = new ParcelFileDescriptor.AutoCloseOutputStream(pipe[1])) {
                    out.write(text.getBytes(StandardCharsets.UTF_8));
                } catch (IOException ignored) {
                    // The reader went away.
                }
            }, "FilesProvider").start();
            return pipe[0];
        } catch (IOException e) {
            throw new FileNotFoundException(e.toString());
        }
    }

    @Override
    public Cursor query(Uri uri, String[] projection, String selection, String[] selectionArgs, String sortOrder) {
        String text = content(uri);
        if (text == null) return null;
        MatrixCursor cursor = new MatrixCursor(new String[] {OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE});
        cursor.addRow(new Object[] {uri.getLastPathSegment(), text.getBytes(StandardCharsets.UTF_8).length});
        return cursor;
    }

    @Override
    public Uri insert(Uri uri, ContentValues values) {
        return null;
    }

    @Override
    public int delete(Uri uri, String selection, String[] selectionArgs) {
        return 0;
    }

    @Override
    public int update(Uri uri, ContentValues values, String selection, String[] selectionArgs) {
        return 0;
    }
}
