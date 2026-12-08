# HandyOCR

HandyOCR is a standalone macOS app for reviewing OCR on handwritten PDFs. It requires macOS 26 or later. The packaged app is built for Apple silicon.

Open HandyOCR and choose a PDF from the folder tree. The middle pane displays the original PDF. The right pane displays the embedded text for the selected page. Use the arrows above the PDF to switch pages.

**Improve OCR** runs Apple's on-device Vision document recognition across the PDF. It uses the same request and rendering settings as Alexandria. Use **Current** and **Improved** to compare the two text versions. **Save** writes the improved text as an invisible searchable layer and makes a uniquely named backup beside the PDF. Pages where OCR recovers no text retain their existing content. Pages with existing text or annotations are flattened before adding the replacement text layer, so their visible content remains but their original interactive elements may be lost.

On first launch, HandyOCR opens ~/HandyOCR if it exists. Use **File → Open Folder** or **File → Open PDF** to select a different location.

To build from source with Xcode installed, run ./build.sh. The script produces HandyOCR.app and HandyOCR-macOS.zip in this folder.

**ChatGPT Transcribe This Page** is a single-page quality preview using the OpenAI Responses API. Enter an OpenAI API key and select **Send Page to OpenAI**. The app sends the selected page image and has separate API billing. You can edit and copy the transcript. The PDF Save button continues to use the Apple Vision results.

On macOS 27 or later, **Apple Intelligence → Transcribe on Mac** sends the current page image to the built-in on-device model. This preview requires Apple Intelligence enabled in System Settings. It needs no API key and provides editable, copyable text.
