package app.maxwell.companion;

import android.content.ContentProvider;
import android.content.ContentValues;
import android.database.Cursor;
import android.database.MatrixCursor;
import android.net.Uri;
import android.os.ParcelFileDescriptor;
import android.provider.OpenableColumns;

import java.io.File;
import java.io.FileNotFoundException;

/**
 * ClipProvider holds the one picture that the Mac's owner copied last. Android's clipboard
 * carries a picture as an address at an app, never as the picture itself, and the agent, which
 * is no app, has no address to give. It writes the picture here and puts this address on the
 * clipboard, which then lets the app that pastes read it. Only a caller that may inject input
 * reaches it otherwise: the shell user may, and no app from a store can.
 */
public final class ClipProvider extends ContentProvider {
    private static final String PICTURE_FILE_NAME = "clip-picture.png";
    private static final String PICTURE_MIME_TYPE = "image/png";

    @Override
    public boolean onCreate() {
        return true;
    }

    @Override
    public ParcelFileDescriptor openFile(Uri uri, String mode) throws FileNotFoundException {
        int fileMode = mode.contains("w")
                ? ParcelFileDescriptor.MODE_WRITE_ONLY | ParcelFileDescriptor.MODE_CREATE | ParcelFileDescriptor.MODE_TRUNCATE
                : ParcelFileDescriptor.MODE_READ_ONLY;
        return ParcelFileDescriptor.open(pictureFile(), fileMode);
    }

    // Apps that paste ask for the file's name and size before they read it.
    @Override
    public Cursor query(Uri uri, String[] projection, String selection, String[] selectionArguments, String sortOrder) {
        MatrixCursor cursor = new MatrixCursor(new String[] {OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE});
        cursor.addRow(new Object[] {PICTURE_FILE_NAME, pictureFile().length()});
        return cursor;
    }

    @Override
    public String getType(Uri uri) {
        return PICTURE_MIME_TYPE;
    }

    @Override
    public Uri insert(Uri uri, ContentValues values) {
        return null;
    }

    @Override
    public int delete(Uri uri, String selection, String[] selectionArguments) {
        return 0;
    }

    @Override
    public int update(Uri uri, ContentValues values, String selection, String[] selectionArguments) {
        return 0;
    }

    private File pictureFile() {
        return new File(getContext().getFilesDir(), PICTURE_FILE_NAME);
    }
}
