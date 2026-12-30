@ECHO OFF
SETLOCAL ENABLEEXTENSIONS DISABLEDELAYEDEXPANSION
COLOR 0A
TITLE Repair Windows Using an Offline Image

:------------------------------------------------------------------------------------------------------------------------

REM Created by: SlyFox1186
REM GitHub: https://github.com/slyfox1186/script-repo/blob/main/Batch/dism-fix-windows-errors-using-an-offline-image.bat

REM Repairs the running Windows installation from a local Windows image, so nothing is downloaded unless you allow it.

REM Before running this script, do one of the following:
REM   - Double-click a Windows ISO file so that it opens as a drive.
REM   - Put install.wim or install.esd (from the "sources" folder of an ISO) in the same folder as this script.
REM Use an ISO with the same version, edition and language as your Windows, and the newest one available.

:------------------------------------------------------------------------------------------------------------------------

REM A variable named ERRORLEVEL left by a parent script would hide the real exit codes
SET "ERRORLEVEL="
SET "RESTART="

REM Sysnative exists only when a 32-bit program started this script. It leads to the real 64-bit tools.
SET "SYS=%SystemRoot%\System32"
IF EXIST "%SystemRoot%\Sysnative\cmd.exe" SET "SYS=%SystemRoot%\Sysnative"
SET "DISM=%SYS%\Dism.exe"
SET "NTKEY=HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion"
SET "WORK="
SET "IMAGE="
SET "RESULT=1"

:------------------------------------------------------------------------------------------------------------------------

REM DISM and SFC need administrator rights
REM Exit codes are compared with 0 because Windows errors can be negative, which IF ERRORLEVEL 1 treats as success
"%SYS%\fltmc.exe" >NUL 2>&1
IF "%ERRORLEVEL%"=="0" GOTO IS_ADMIN
IF "%~1"=="ELEVATED" GOTO NO_ADMIN

REM CMD is started by name because the default "Run as administrator" command breaks on folder names like "Downloads (1)"
SET "SELF=%~f0"
SET "PS=%SYS%\WindowsPowerShell\v1.0\powershell.exe"
ECHO Asking for administrator rights...
"%PS%" -NoProfile -Command "$q=[char]34; try { Start-Process -FilePath $env:ComSpec -ArgumentList ('/D /C '+$q+$q+$env:SELF+$q+' ELEVATED'+$q) -Verb RunAs -WindowStyle Maximized -ErrorAction Stop } catch { exit 1 }"
IF "%ERRORLEVEL%"=="0" EXIT /B 0

:NO_ADMIN
ECHO=
ECHO Administrator rights were not granted, so nothing was changed.
ECHO Right-click this script, choose "Run as administrator", and accept the prompt.
GOTO FINISH

:------------------------------------------------------------------------------------------------------------------------
:IS_ADMIN

REM An image beside the script wins over one on a mounted ISO
FOR %%F IN ("%~dp0install.wim" "%~dp0install.esd") DO (
    IF NOT DEFINED IMAGE IF EXIST "%%~F" SET "IMAGE=%%~F"
)
FOR %%D IN (C D E F G H I J K L M N O P Q R S T U V W X Y Z) DO (
    FOR %%E IN (wim esd) DO (
        IF NOT DEFINED IMAGE IF EXIST "%%D:\sources\install.%%E" SET "IMAGE=%%D:\sources\install.%%E"
    )
)
IF DEFINED IMAGE GOTO IMAGE_FOUND

ECHO No Windows image was found beside this script or in the "sources" folder of any drive.
ECHO=
ECHO Double-click a Windows ISO file so that it opens as a drive, then run this script again.
ECHO You can also copy install.wim or install.esd from the ISO into this folder:
ECHO "%~dp0"
GOTO FINISH

:------------------------------------------------------------------------------------------------------------------------
:IMAGE_FOUND

SET "WORK=%TEMP%\dism-repair-%RANDOM%%RANDOM%"
MD "%WORK%"
IF NOT EXIST "%WORK%\" (
    SET "WORK="
    ECHO A temporary folder could not be created, so nothing was changed. Check the free space on your Windows drive.
    GOTO FINISH
)

CALL :READ_REG PC_EDITION EditionID
CALL :READ_REG PC_BUILD CurrentBuild
CALL :READ_REG PC_REVISION UBR
IF DEFINED PC_REVISION SET /A "PC_REVISION=PC_REVISION"
SET "PC_ARCH=%PROCESSOR_ARCHITECTURE%"
IF DEFINED PROCESSOR_ARCHITEW6432 SET "PC_ARCH=%PROCESSOR_ARCHITEW6432%"
IF /I "%PC_ARCH%"=="AMD64" SET "PC_ARCH=x64"

"%DISM%" /English /Get-ImageInfo /ImageFile:"%IMAGE%"
IF NOT "%ERRORLEVEL%"=="0" (
    ECHO=
    ECHO DISM could not read the image file. It may be damaged or incomplete. Download the ISO again.
    ECHO "%IMAGE%"
    GOTO FINISH
)

ECHO=
ECHO Image file:   "%IMAGE%"
ECHO Your Windows: %PC_EDITION% %PC_ARCH%, build %PC_BUILD%.%PC_REVISION%
ECHO ^(The edition "Core" is Windows Home and "Professional" is Windows Pro.^)

:------------------------------------------------------------------------------------------------------------------------
:ASK_INDEX

ECHO=
SET "INDEX="
SET /P "INDEX=Enter the index number that matches your Windows, or press Enter to quit: "
IF NOT DEFINED INDEX GOTO CANCELLED
SET "INDEX=%INDEX:"=%"
IF NOT DEFINED INDEX GOTO CANCELLED
FOR /F "delims=0123456789" %%A IN ("%INDEX%") DO GOTO BAD_INDEX
"%DISM%" /English /Get-ImageInfo /ImageFile:"%IMAGE%" /Index:"%INDEX%" >"%WORK%\info.txt" 2>&1
IF "%ERRORLEVEL%"=="0" GOTO COMPARE
TYPE "%WORK%\info.txt"
ECHO=
ECHO DISM could not read image number %INDEX%. Check the number, and check that the ISO or drive is still connected.
GOTO ASK_INDEX

:BAD_INDEX
ECHO Type only the index number, for example 6.
GOTO ASK_INDEX

:------------------------------------------------------------------------------------------------------------------------
:COMPARE

REM The trailing space in each name skips DISM's own "Version:" banner line
SET "IMG_EDITION="
SET "IMG_VERSION="
SET "IMG_REVISION="
SET "IMG_ARCH="
FOR /F "usebackq tokens=1,2 delims=:" %%A IN ("%WORK%\info.txt") DO (
    IF "%%A"=="Edition " SET "IMG_EDITION=%%B"
    IF "%%A"=="Version " SET "IMG_VERSION=%%B"
    IF "%%A"=="ServicePack Build " SET "IMG_REVISION=%%B"
    IF "%%A"=="Architecture " SET "IMG_ARCH=%%B"
)
SET "IMG_BUILD="
FOR /F "tokens=3 delims=. " %%A IN ("%IMG_VERSION%") DO SET "IMG_BUILD=%%A"
IF DEFINED IMG_EDITION SET "IMG_EDITION=%IMG_EDITION: =%"
IF DEFINED IMG_REVISION SET "IMG_REVISION=%IMG_REVISION: =%"
IF DEFINED IMG_ARCH SET "IMG_ARCH=%IMG_ARCH: =%"

ECHO=
ECHO Chosen image: %IMG_EDITION% %IMG_ARCH%, build %IMG_BUILD%.%IMG_REVISION%
ECHO Your Windows: %PC_EDITION% %PC_ARCH%, build %PC_BUILD%.%PC_REVISION%

SET "MATCH=1"
IF /I NOT "%IMG_EDITION%"=="%PC_EDITION%" SET "MATCH=0"
IF /I NOT "%IMG_ARCH%"=="%PC_ARCH%" SET "MATCH=0"
IF NOT "%IMG_BUILD%"=="%PC_BUILD%" SET "MATCH=0"
IF "%MATCH%"=="1" GOTO PREPARE

ECHO=
ECHO WARNING: The image does not match your Windows, so the repair may not find the files it needs.
"%SYS%\choice.exe" /C YN /N /M "Use it anyway? [Y/N] "
IF NOT "%ERRORLEVEL%"=="1" GOTO ASK_INDEX

:------------------------------------------------------------------------------------------------------------------------
:PREPARE

REM Microsoft documents WIM files as a repair source, but not ESD files
SET "SOURCE=wim:%IMAGE%:%INDEX%"
IF /I NOT "%IMAGE:~-4%"==".esd" GOTO REPAIR

ECHO=
ECHO Converting the ESD image to a temporary WIM file. This takes a while and needs several GB of free space.
"%DISM%" /Export-Image /SourceImageFile:"%IMAGE%" /SourceIndex:"%INDEX%" /DestinationImageFile:"%WORK%\install.wim" /Compress:max /CheckIntegrity
IF NOT "%ERRORLEVEL%"=="0" (
    ECHO=
    ECHO The ESD image could not be converted, so no repair was made.
    ECHO Check that your Windows drive has several GB free. If it does, download the ISO again.
    GOTO FINISH
)
SET "SOURCE=wim:%WORK%\install.wim:1"

:------------------------------------------------------------------------------------------------------------------------
:REPAIR

ECHO=
ECHO Step 1 of 3: Repairing the Windows component store from the image. This can take a long time.
"%DISM%" /Online /Cleanup-Image /RestoreHealth /Source:"%SOURCE%" /LimitAccess /NoRestart
CALL :SAVE_CODE REPAIR %ERRORLEVEL%
IF "%REPAIR_OK%"=="1" GOTO SCAN

ECHO=
ECHO The repair from the image failed with code %REPAIR_CODE%.
ECHO If DISM shows error 0x800f081f, the image lacks the needed files, usually because Windows has newer updates than the image.
ECHO DISM log: "%SystemRoot%\Logs\DISM\dism.log"
ECHO=
"%SYS%\choice.exe" /C YN /N /M "Try again and let DISM download files from Windows Update? [Y/N] "
IF NOT "%ERRORLEVEL%"=="1" GOTO REPAIR_FAILED

ECHO=
"%DISM%" /Online /Cleanup-Image /RestoreHealth /Source:"%SOURCE%" /NoRestart
CALL :SAVE_CODE REPAIR %ERRORLEVEL%
IF "%REPAIR_OK%"=="1" GOTO SCAN

:REPAIR_FAILED
ECHO=
ECHO WINDOWS WAS NOT REPAIRED. The last DISM code was %REPAIR_CODE%.
ECHO SFC was not run, because it takes its files from the component store that could not be repaired.
ECHO Try a newer ISO that matches your Windows. If you did not allow Windows Update, run this script again and allow it.
GOTO FINISH

:------------------------------------------------------------------------------------------------------------------------
:SCAN

ECHO=
ECHO Step 2 of 3: Checking and repairing the Windows system files.
"%SYS%\sfc.exe" /SCANNOW

ECHO=
ECHO Step 3 of 3: Removing outdated files from the component store.
"%DISM%" /Online /Cleanup-Image /StartComponentCleanup /NoRestart
CALL :SAVE_CODE CLEANUP %ERRORLEVEL%

ECHO=
ECHO ------------------------------------------------------------
ECHO Component store: repair finished.
ECHO System files:    read the SFC message under step 2 for the result.
IF "%CLEANUP_OK%"=="1" (
    ECHO Cleanup:         finished.
    SET "RESULT=0"
) ELSE (
    ECHO Cleanup:         failed with code %CLEANUP_CODE%. This does not undo the repair.
    ECHO                  Restart Windows and run this script again. If it still fails, read the DISM log.
)
ECHO Logs:            "%SystemRoot%\Logs\DISM\dism.log" and "%SystemRoot%\Logs\CBS\CBS.log"
ECHO ------------------------------------------------------------
IF DEFINED RESTART (
    ECHO=
    ECHO Restart Windows to finish the repair, then run this script once more if SFC could not fix everything.
)
GOTO FINISH

:------------------------------------------------------------------------------------------------------------------------
:CANCELLED

ECHO=
ECHO Cancelled. Nothing was changed.

:------------------------------------------------------------------------------------------------------------------------
:FINISH

IF NOT DEFINED WORK GOTO GOODBYE
DEL /Q "%WORK%\info.txt" "%WORK%\install.wim" >NUL 2>&1
RD "%WORK%"
IF EXIST "%WORK%" ECHO This temporary folder could not be removed. You can delete it: "%WORK%"

:GOODBYE
ECHO=
ECHO Press any key to exit...
PAUSE >NUL
EXIT /B %RESULT%

:------------------------------------------------------------------------------------------------------------------------

REM CALL :READ_REG variable value-name
:READ_REG
SET "%~1="
FOR /F "tokens=1,2,*" %%A IN ('%SYS%\reg.exe QUERY "%NTKEY%" /V %~2 2^>NUL') DO IF /I "%%A"=="%~2" SET "%~1=%%C"
EXIT /B 0

:------------------------------------------------------------------------------------------------------------------------

REM CALL :SAVE_CODE prefix exit-code. Sets prefix_CODE and prefix_OK. Code 3010 is success that needs a restart.
:SAVE_CODE
SET "%~1_CODE=%~2"
SET "%~1_OK=0"
IF "%~2"=="0" SET "%~1_OK=1"
IF "%~2"=="3010" (
    SET "%~1_OK=1"
    SET "RESTART=1"
)
EXIT /B 0
