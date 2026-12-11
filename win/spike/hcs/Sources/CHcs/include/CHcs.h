#pragma once
#include <winsock2.h>
#include <windows.h>
#include <computecore.h>
#include <objbase.h>
#define BROMURE_AF_HYPERV 34
#define BROMURE_HV_PROTOCOL_RAW 1
typedef struct { ADDRESS_FAMILY Family; USHORT Reserved; GUID VmId; GUID ServiceId; } BROMURE_SOCKADDR_HV;
