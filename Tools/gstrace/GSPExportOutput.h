/* SPDX-License-Identifier: GPL-3.0-or-later */
#ifndef GSP_EXPORT_OUTPUT_H
#define GSP_EXPORT_OUTPUT_H
#import <GSPerformance/GSPExporter.h>

/* CLI-internal, deliberately not an installed framework header. The caller
   owns standardOutput; named-file output owns and closes its partial stream.
   Exceptions propagate after the existing partial-file cleanup. */
void GSPInstallExportSignalHandlers(void);
int GSPWriteExportOutput(GSPTrace *trace, GSPProcess *process,
                        NSString *format, NSString *table, NSString *weight,
                        BOOL persistent, GSPExportOptions options,
                        NSString *output, FILE *standardOutput);
#endif
