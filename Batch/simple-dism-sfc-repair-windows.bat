@ECHO OFF
SETLOCAL ENABLEEXTENSIONS DISABLEDELAYEDEXPANSION
COLOR 0A
TITLE SIMPLE DISM AND SFC REPAIR

:----------------------------------------------------------------------------------

REM GitHub: https://github.com/slyfox1186/script-repo/tree/main/Batch

REM USE THIS TO FIX AND REPAIR CORRUPTED WINDOWS 10 AND 11 IMAGES

:----------------------------------------------------------------------------------

IF NOT "%~1"=="MAX" START "" /MAX CMD /D /C CALL "%~f0" MAX & GOTO :EOF

:----------------------------------------------------------------------------------

REM A variable named ERRORLEVEL left by a parent script would hide the real exit codes
SET "ERRORLEVEL="
SET "FLAG="

FLTMC >NUL 2>&1
IF NOT "%ERRORLEVEL%"=="0" (
    ECHO This script needs administrator rights, so nothing was changed.
    ECHO Right-click it and choose "Run as administrator".
    ECHO=
    PAUSE
    EXIT /B 1
)

:----------------------------------------------------------------------------------

ECHO DISM ^& SFC & ECHO=
ECHO [1] NO RESTART
ECHO [2] RESTART PC
ECHO [3] EXIT & ECHO=

CHOICE /C 123 /N
IF "%ERRORLEVEL%"=="1" GOTO RUNTHIS
IF "%ERRORLEVEL%"=="2" SET "FLAG=A" & GOTO RUNTHIS
EXIT /B 0

:----------------------------------------------------------------------------------

:RUNTHIS
CLS
DISM /Online /Cleanup-Image /RestoreHealth /NoRestart
SET "CODE=%ERRORLEVEL%"
IF "%CODE%"=="0" GOTO REPAIRED
IF "%CODE%"=="3010" GOTO REPAIRED

ECHO=
ECHO WINDOWS WAS NOT REPAIRED. DISM failed with code %CODE%, so SFC was not run and the PC will not restart.
ECHO Check your internet connection and read "%SystemRoot%\Logs\DISM\dism.log".
ECHO=
PAUSE
EXIT /B 1

:----------------------------------------------------------------------------------

:REPAIRED
ECHO=
SFC /SCANNOW
ECHO=
DISM /Online /Cleanup-Image /StartComponentCleanup /NoRestart
IF "%CODE%"=="3010" ECHO= & ECHO Restart Windows to finish the repair.

:----------------------------------------------------------------------------------

IF "%FLAG%"=="A" (
    SHUTDOWN /R /T 1
    GOTO :EOF
)

:----------------------------------------------------------------------------------

ECHO=
PAUSE
