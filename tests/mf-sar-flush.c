/* Wine's audio renderer may receive a flush before the session sets a type
 * or after it shuts the sink down. Neither call has an audio client to reset.
 *
 * x86_64-w64-mingw32-clang -O2 -o mf-sar-flush.exe mf-sar-flush.c -lmf -lmfplat -lole32
 */
#define COBJMACROS
#include <windows.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mferror.h>
#include <stdio.h>

#define CHECK(call, expected) do { \
    HRESULT hr = (call); \
    if (hr != (expected)) { \
        fprintf(stderr, "%s returned %#lx, expected %#lx\n", #call, (long)hr, (long)(expected)); \
        return 1; \
    } \
} while (0)

int main(void)
{
    IMFMediaTypeHandler *handler;
    IMFMediaType *type;
    IMFMediaSink *sink;
    IMFStreamSink *stream;

    CHECK(CoInitializeEx(NULL, COINIT_MULTITHREADED), S_OK);
    CHECK(MFStartup(MF_VERSION, MFSTARTUP_FULL), S_OK);
    CHECK(MFCreateAudioRenderer(NULL, &sink), S_OK);
    CHECK(IMFMediaSink_GetStreamSinkByIndex(sink, 0, &stream), S_OK);
    CHECK(IMFStreamSink_Flush(stream), S_OK);

    CHECK(IMFStreamSink_GetMediaTypeHandler(stream, &handler), S_OK);
    CHECK(IMFMediaTypeHandler_GetMediaTypeByIndex(handler, 0, &type), S_OK);
    CHECK(IMFMediaTypeHandler_SetCurrentMediaType(handler, type), S_OK);
    CHECK(IMFStreamSink_Flush(stream), S_OK);
    IMFMediaType_Release(type);
    IMFMediaTypeHandler_Release(handler);

    CHECK(IMFMediaSink_Shutdown(sink), S_OK);
    CHECK(IMFStreamSink_Flush(stream), MF_E_STREAMSINK_REMOVED);
    IMFStreamSink_Release(stream);
    IMFMediaSink_Release(sink);
    CHECK(MFShutdown(), S_OK);
    CoUninitialize();
    puts("PASS: audio renderer flush before a type, with a type and after shutdown");
    return 0;
}
