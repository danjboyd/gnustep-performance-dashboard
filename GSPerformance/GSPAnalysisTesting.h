/* SPDX-License-Identifier: LGPL-2.1-or-later */
#ifndef GSP_ANALYSIS_TESTING_H
#define GSP_ANALYSIS_TESTING_H

@class GSPGrowthSite, GSPHang;
/* Private test seam, deliberately absent from installed/public headers.
   Tests override only within a serial scope and restore in @finally.
   Never change while another thread is running an analysis. */
typedef GSPGrowthSite *(*GSPGrowthSiteFactoryFunction)(void);
extern GSPGrowthSiteFactoryFunction GSPGrowthSiteFactory;

typedef GSPHang *(*GSPHangFactoryFunction)(void);
extern GSPHangFactoryFunction GSPHangFactory;

#endif
