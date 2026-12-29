# SPDX-License-Identifier: GPL-2.0-or-later

# CHZ Atari Disk Partitioning Tool
#
# Copyright (c) 2025 - 2026 Christian Zietz <czietz@gmx.net>
#

import std/os
import std/strformat
import std/strutils
import std/options
import std/endians
import std/random
import std/assertions
import std/cmdline

import crc32

### GLOBAL VARIABLES AND TYPES ###

const ProgramBanner   = "CHZ Atari Disk Partitioning Tool - "
when defined(avoidGit):
    const GitBanner   = "(local)"
else:
    const GitBanner   = staticExec("git describe --tags --always --dirty")
const CopyrightBanner = "(C) 2026 Christian Zietz <czietz@gmx.net>\n" &
                        "This program is free software; you can redistribute it and/or modify\n" &
                        "it under the terms of the GNU General Public License."

type PartitionType = enum TypeDOS, TypeAtari, TypeGPT

type TOSSupport = enum TOS100, TOS104, TOS404

const maxSizeTOS = [TOS100: 256, TOS104: 512, TOS404: 1024]

type
    DOSPart_ID = uint8
    AtariPart_ID = array[3,char]

    UnionPart_ID = object
        case kind: PartitionType
        of TypeAtari: a: AtariPart_ID
        of TypeDOS: m: DOSPart_ID
        of TypeGPT: discard # dummy, not used

# command line handling
var params: seq[string]

### LIBCMINI / ATARI STUBBING CODE ###

# use disk-image on non-Atari platform
const useDiskImage {.booldefine.}: bool = not defined(atari)

when defined(atari):
    proc Random(): clong {.header: "<osbind.h>".}

# on Atari, we use Cconrs for better line editing
when defined(atari):
    type
        Line {.importc: "_CCONLINE", header: "<osbind.h>".} = object
            maxlen: int
            actuallen: int
            buffer: array[255,char]
    proc Cconrs(line: ptr[Line]) {.importc, header: "<osbind.h>".}
    proc readInputLine(): string =
        var l: Line
        l.maxlen = l.buffer.len
        Cconrs(addr l)
        echo ""
        if l.actuallen>0:
            return substr(l.buffer[0..(l.actuallen-1)])
        else:
            return ""

else:
    proc readInputLine(): string =
        stdin.readLine()

# test if we run under EmuTOS
when defined(atari):

    import std/volatile

    const
        SysBase = 0x4f2
        EtosMagic = 0x45544f53 # _ETOS
    proc Super(val: clong): clong {.header: "<osbind.h>".}
    proc SuperToUser(val: clong)  {.header: "<osbind.h>".}

    proc checkEmuTOS(): bool =
        let old_ssp = Super(0)
        # Use a volatileLoad to make sure that value
        # is really being read between the Super/SuperToUser calls.
        let osheader = volatileLoad(cast[ptr clong](SysBase))
        let rsvd = volatileLoad(cast[ptr clong](osheader+0x2c))
        SuperToUser(old_ssp)
        return (rsvd == EtosMagic)

    # cache result
    proc isEmuTOS(): bool =
        let check {.global.} = checkEmuTOS()
        return check


### XHDI LIBRARY ###

when defined(atari):
    {.compile: "xhdi.c".}

    proc XHGetVersion(): clong {.importc, header: "xhdi.h".}
    proc XHInqTarget(major: cushort, minor: cushort, blksize: ptr[culong], flags: ptr[culong], name: cstring): clong {.importc, header: "xhdi.h".}
    proc XHGetCapacity(major: cushort, minor: cushort, blocks: ptr[culong], blksize: ptr[culong]): clong {.importc, header: "xhdi.h".}
    proc XHReadWrite(major: cushort, minor: cushort, rwflag: cushort, recno: culong, count: cushort, buf: pointer): clong {.importc, header: "xhdi.h".}


### HELPER FUNCTIONS ###

# evaluated at compile-time!
# e.g. converts "ABC" to ['A','B','C']

template toArr(s: static[string]): untyped =
    var arr: array[s.len,char]
    for i in 0 ..< s.len:
        arr[i] = s[i]
    arr


# takes an Atari or DOS partition ID and wraps it in a 'union'
template mkPartID(x: AtariPart_ID): Option[UnionPart_ID] = some(UnionPart_ID(kind: TypeAtari, a: x))
template mkPartID(x: DOSPart_ID): Option[UnionPart_ID] = some(UnionPart_ID(kind: TypeDOS, m: x))

# convert a partition ID to a suitable string representation
func `$`(p: UnionPart_ID): string {.used.} =
    case p.kind:
        of TypeDOS:
            result = p.m.toHex(2)
        of TypeAtari:
            result = p.a[0] & p.a[1] & p.a[2]
        else:
            result = ""

template isFAT32(part: Option[UnionPart_ID]): bool =
    (part.isSome()) and
    ((part.get().kind == TypeDOS and part.get().m == DOSPart_FAT32) or
     (part.get().kind == TypeAtari and part.get().a == AtariPart_FAT32))

### MENU CODE ###

type
    MenuItem = object
        val: int
        key: char
        text: string
        help: string

proc displayMenu(prompt: string, items: openArray[MenuItem], implicitquit = true): Option[int] =

    while true:
        echo "\n" & prompt & ":"
        for i in items:
            echo fmt"[{i.key}] {i.text}"
            if i.help != "":
                echo "    " & i.help

        if implicitquit:
            echo "[Q] Quit program, discarding changes"

        stdout.write "["
        for i in items:
            stdout.write i.key

        if implicitquit:
            stdout.write "Q"

        stdout.write "] > "
        stdout.flushFile()

        let choice = readInputLine().strip().toUpperAscii()

        for i in items:
            if choice == $(i.key):
                return some(i.val)

        if implicitquit:
            if choice == "Q":
                return  # without return value

        echo fmt"Invalid input '{choice}'"


proc getNumber(prompt: string, min: int, max: int, implicitquit = true): Option[int] =

    while true:
        echo "\n" & prompt & ":"

        stdout.write fmt"[{min}-{max}"

        if implicitquit:
            stdout.write ", Q to quit"

        stdout.write "] > "
        stdout.flushFile()

        let choice = readInputLine().strip().toUpperAscii()

        if implicitquit:
            if choice == "Q":
                return  # without return value

        try:
            let number = choice.parseInt()
            if (number >= min) and (number <= max):
                return some(number)
        except ValueError:
            discard

        echo fmt"Invalid input '{choice}'"

proc getPartID(prompt: string, t: PartitionType): Option[UnionPart_ID] =

    if (t != TypeDOS) and (t != TypeAtari):
        return # without return value

    while true:
        echo "\n" & prompt & ":"

        if t == TypeDOS:
            stdout.write("[e.g. 0c, or Enter for FAT16] > ")
        else:
            stdout.write("[e.g. F32, or Enter for FAT16] > ")
        stdout.flushFile()

        let choice = readInputLine().strip()

        if choice == "":
            return # without return value

        if t == TypeDOS:
            try:
                let number = choice.parseHexInt()
                if (number > 0) and (number <= 255):
                    return mkPartID(DOSPart_ID(number))
            except ValueError:
                discard

        if t == TypeAtari:
            if choice.len == 3:
                let t: AtariPart_ID = [choice[0],choice[1],choice[2]]
                return mkPartID(t)

        echo fmt"Invalid input '{choice}'"

### DISK WRITE CODE ###

const SectSize = 512
const SectPerMiB = 1024*1024 div SectSize

type
    Sector = array[SectSize, uint8]

    Partition = object
        start: int
        length: int
        partID: Option[UnionPart_ID] = none(UnionPart_ID)

const sizeZero = 8
var zeroBuffer {.align(2).}: array[sizeZero, Sector]

when useDiskImage:

    proc getDiskSize(unit: int): int =
        # write to file
        let fz = int(getFileSize(params[0]) div SectSize)
        return fz

    proc getDiskName(unit: int): Option[string] =
        # write to file
        some(fmt"Disk image '{params[0]}'")

    proc getAvailableDisks(menu_disk: var seq[MenuItem]) =
        # write to file
        menu_disk.add(MenuItem(val: 0, key: 'A', text: getDiskName(0).get(), help: fmt"Size: {getDiskSize(0) div SectPerMiB} MiB"))

else:   # not useDiskImage

    proc getDiskSize(unit: int): int =
        var blksize: culong
        var blocks: culong
        let retval = XHGetCapacity(cushort(unit), 0, addr blocks, addr blksize)
        if (retval == 0) and (blocks > 0) and (blksize == SectSize):
            result = int(blocks) * (int(blksize) div SectSize)
        else:
            result = 0

    proc getDiskName(unit: int): Option[string] =
        var
            blksize: culong
            flags: culong
            name = newString(33)

        let retval = XHInqTarget(cushort(unit), 0, addr blksize, addr flags, name.cstring)
        if (retval == 0) and (blksize > 0):
            if blksize != SectSize:
                echo fmt"Warning: Disk '{$(name.cstring)}': unsupported sector size {blksize}"
            return some($(name.cstring))
        else:
            return # none

    proc getAvailableDisks(menu_disk: var seq[MenuItem]) =
        const busnames = ["ACSI", "SCSI", "IDE", "SD-Card", "USB"]
        var
            cnt = 0

        let units = {0..19, 24, 32..39}
        for unit in units:
            let diskName = getDiskName(unit)
            if diskName.isSome:
                let bus = unit div 8
                let dev = unit mod 8
                let siz = getDiskSize(unit) div SectPerMiB
                menu_disk.add(MenuItem(val: unit, key: chr(ord('A')+cnt), text: diskName.get(), help: fmt"Bus: {busnames[bus]}. Device: {dev}. Size: {siz} MiB"))
                cnt = cnt+1


proc diskWrite(unit: int, sectNum: int, sectData: Sector, byteswap: bool, partition: Option[Partition] = none(Partition)) =

    var realSectNum: int
    if partition.isSome:
        let part = partition.get()
        realSectNum = sectNum + part.start
        doAssert(sectNum < part.length, "attempted to write outside of partition")
    else:
        realSectNum = sectNum

    # swap out of place in order not to corrupt passed data
    var realSectData = sectData
    if byteswap:
        for k in countup(0, SectSize-1, 2):
            let temp = realSectData[k]
            realSectData[k] = realSectData[k+1]
            realSectData[k+1] = temp

    when useDiskImage:
        # write to file
        let tmpFile = open(params[0], mode = fmReadWriteExisting)
        tmpFile.setFilePos(realSectNum * SectSize)
        let numWritten = tmpFile.writeBuffer(addr realSectData, SectSize)
        if numWritten != SectSize:
            raise newException(IOError, "could not write to file")
        tmpFile.close()
    else: # not useDiskImage
        # on EmuTOS one can bypass potential additional byte-swapping by the disk driver
        let rwflag = (if isEmuTOS(): (0x80 + 1) else: 1)
        let retval = XHReadWrite(cushort(unit), 0, cushort(rwflag), culong(realSectNum), 1, addr realSectData)
        if retval != 0:
            raise newException(IOError, "could not write to disk")

proc diskZero(unit: int, sectNum: int, sectCount: int, partition: Option[Partition] = none(Partition)) =

    var realSectNum: int
    var remaining = sectCount

    if partition.isSome:
        let part = partition.get()
        realSectNum = sectNum + part.start
        doAssert(sectNum+sectCount <= part.length, "attempted to write outside of partition")
    else:
        realSectNum = sectNum

    when useDiskImage:
        # write to file
        let tmpFile = open(params[0], mode = fmReadWriteExisting)
        tmpFile.setFilePos(realSectNum * SectSize)
        while remaining > 0:
            let numWrite = if remaining > sizeZero: sizeZero else: remaining
            let numWritten = tmpFile.writeBuffer(addr zeroBuffer, numWrite * SectSize)
            if numWritten != numWrite * SectSize:
                raise newException(IOError, "could not write to file")
            remaining = remaining - numWrite
        tmpFile.close()
    else: # not useDiskImage
        while remaining > 0:
            let numWrite = if remaining > sizeZero: sizeZero else: remaining
            let retval = XHReadWrite(cushort(unit), 0, 1, culong(realSectNum), cushort(numWrite), addr zeroBuffer)
            if retval != 0:
                raise newException(IOError, "could not write to disk")
            remaining = remaining - numWrite
            realSectNum = realSectNum + numWrite

### PARTITON TABLE CODE ###

type
    DOSPart {.packed.} = object
        bootable:   uint8 = 0
        chs_start:  array[3,uint8]
        part_id:    DOSPart_ID = 0
        chs_end:    array[3,uint8]
        lba_start:  uint32
        lba_size:   uint32

    DOSMBR {.packed.} = object
        filler1:    array[440,uint8]
        signature:  uint32
        filler2:    uint16 = 0
        parttable:  array[4,DOSPart]
        magic:      array[2,uint8] = [0x55, 0xaa]

    AtariPart {.packed.} = object
        active:     uint8 = 0
        part_id:    AtariPart_ID
        lba_start:  uint32
        lba_size:   uint32

    AtariMBR {.packed.} = object
        filler1:    array[448,uint8]
        checksum:   uint16
        disk_size:  uint32
        parttable:  array[4,AtariPart]
        badsect:    uint32  # not used
        badsize:    uint32  # not used
        filler2:    uint16

# convert a LBA to CHS, using an assumed fake geometry
# Atari does not care about CHS, but some disk editing tools might complain
# if the CHS values don't look sensible
const CHSSectorsPerTrack = 63 # maximum permitted value
const CHSNumberOfHeads = 255 # maximum permitted value
func LBA2CHS(lba: int): array[3,uint8] =
    let Temp = lba div CHSSectorsPerTrack
    let Sector = (lba mod CHSSectorsPerTrack) + 1
    let Head = Temp mod CHSNumberOfHeads
    let Cylinder = Temp div CHSNumberOfHeads

    if Cylinder <= 1023: # maximum permitted value
        # encode it for MBR (PC BIOS INT13h)
        result = [uint8(Head),uint8(((Cylinder div 256) shl 6) or Sector),uint8(Cylinder mod 256)]
    else:
        result = [0xff,0xff,0xff] # cannot be represented as CHS


const
    DOSPart_FAT16: DOSPart_ID = 0x06
    DOSPart_Extended: DOSPart_ID = 0x05
    DOSPart_Protective: DOSPart_ID = 0xee
    DOSPart_FAT32: DOSPart_ID = 0x0c

func fillDOSPart(p: var DOSPart, start: int, length: int, partID: Option[UnionPart_ID]) =
    p.part_id = (if partID.isSome: partID.get().m else: DOSPart_FAT16)
    p.lba_start = uint32(start)
    p.lba_size = uint32(length)
    littleEndian32(addr p.lba_start, addr p.lba_start)
    littleEndian32(addr p.lba_size, addr p.lba_size)
    p.chs_start = LBA2CHS(start)
    p.chs_end = LBA2CHS(start+length-1)

const
    AtariPart_FAT16: AtariPart_ID = toArr("BGM")
    AtariPart_FAT16_small: AtariPart_ID = toArr("GEM")   # less than 16 MB
    AtariPart_Extended: AtariPart_ID = toArr("XGM")
    AtariPart_FAT32: AtariPart_ID = toArr("F32")

func fillAtariPart(p: var AtariPart, start: int, length: int, partID: Option[UnionPart_ID]) =
    p.active = 1
    p.part_id = (if partID.isSome: partID.get().a else: AtariPart_FAT16)
    if (length < 16*SectPerMiB) and (partID.isNone):
        p.part_id = AtariPart_FAT16_small

    p.lba_start = uint32(start)
    p.lba_size = uint32(length)
    bigEndian32(addr p.lba_start, addr p.lba_start)
    bigEndian32(addr p.lba_size, addr p.lba_size)

template checksum(m: untyped): untyped =
    let MBR2 = cast[array[256,uint16]](m)
    var sum: uint16 = 0
    for k in MBR2:
        var word: uint16
        bigEndian16(addr word, addr k)
        sum = sum + word
    sum

# choose MBR signature so that the checksum does not make it bootable
proc makeMBRUnbootable(m: var DOSMBR) =
    while true:
        m.signature = rand(uint32)    # don't bother with endianness
        let sum = checksum(m)
        if sum != 0x1234:
            break

proc createMBR(unit: int, parts: var openArray[Partition], diskSize: int, tos: Option[TOSSupport], byteswap: bool) =

    var MBR: Sector

    # whether to create Atari or DOS MBR
    let atari = tos.isSome()

    # when more than 4 partitions are requested, create extended partitions
    let numParts = parts.len
    let doExtended = numParts > 4
    let numPrimary = (if doExtended: 3 else: numParts)

    # Create MBR with primary partitions
    if not atari:
        # DOS-style
        var m = DOSMBR()

        for k in 0 ..< numPrimary:
            fillDOSPart(m.parttable[k], start=parts[k].start, length=parts[k].length,
                        partID = parts[k].partID)
        if doExtended:
            # spans the entire remaining length of the disk
            fillDOSPart(m.parttable[3], start=parts[3].start, length=diskSize - parts[3].start,
                        partID=mkPartID(DOSPart_Extended))

        makeMBRUnbootable(m)
        MBR = cast[Sector](m)
    else:
        # Atari-style
        var m = AtariMBR()
        m.disk_size = uint32(diskSize)
        bigEndian32(addr m.disk_size, addr m.disk_size)
        for k in 0 ..< numPrimary:
            fillAtariPart(m.parttable[k], start=parts[k].start, length=parts[k].length,
                          partID = parts[k].partID)
        if doExtended:
            # spans the entire remaining length of the disk
            fillAtariPart(m.parttable[3], start=parts[3].start, length=diskSize - parts[3].start,
                          partID=mkPartID(AtariPart_Extended))

        # calculate checksum so that MBR is NOT bootable
        let sum = checksum(m)
        m.checksum = 0xFFFF'u16 - sum   # 0x1234 would make it bootable
        bigEndian16(addr m.checksum, addr m.checksum)

        MBR = cast[Sector](m)

    diskWrite(unit, 0, MBR, byteswap)

    # Create extended boot records with extended partitions
    if doExtended:
        # location of first extended boot record
        let extendedStart = parts[3].start

        for k in 3 ..< numParts:
            let extendedCurrent = parts[k].start
            # fixup partitions to make space for extended boot record
            parts[k].start = parts[k].start+1
            parts[k].length = parts[k].length-1

            if not atari:
                var m = DOSMBR()

                # start is relative to this boot record
                fillDOSPart(m.parttable[0], start=1, length=parts[k].length, partID=parts[k].partID)

                if k < numParts-1:
                    # another extended partition follows?
                    fillDOSPart(m.parttable[1], start=parts[k+1].start - extendedStart, # relative to the first extended boot record!
                                                length=diskSize - parts[k+1].start, # spans remaining length of disk
                                                partID=mkPartID(DOSPart_Extended))

                MBR = cast[Sector](m)

            else: # atari
                # Atari-style
                var m = AtariMBR()

                fillAtariPart(m.parttable[0], start=1, length=parts[k].length, partID=parts[k].partID)

                if k < numParts-1:
                    # another extended partition follows?
                    fillAtariPart(m.parttable[1], start=parts[k+1].start - extendedStart, # relative to the first extended boot record!
                                                  length=diskSize - parts[k+1].start, # spans remaining length of disk
                                                  partID=mkPartID(AtariPart_Extended))

                MBR = cast[Sector](m)

            diskWrite(unit, extendedCurrent, MBR, byteswap)


### GUID PARTITON TABLE CODE ###

const
    FAT16GUID = [0xA2'u8,0xA0,0xD0,0xEB,0xE5,0xB9,0x33,0x44,0x87,0xC0,0x68,0xB6,0xB7,0x26,0x99,0xC7]

type
    # construct it in a way that is endianness insensitive
    RandomGUID {.packed.} = object
        rand1:      uint32
        rand2:      uint16
        version:    uint16 = 0x4242
        subtype:    uint16 = 0x8383
        rand3:      uint32
        rand4:      uint16

    GPTHeader {.packed.} = object
        signature:  array[8,char] = toArr("EFI PART")
        revision:   array[4,uint8] = [0,0,1,0]
        headersize: uint32
        headercrc:  uint32 = 0
        reserved:   uint32 = 0
        curlba64:   uint64
        backlba64:  uint64
        firstlba64: uint64
        lastlba64:  uint64
        diskguid:   RandomGUID
        partlba64:  uint64
        partnum:    uint32
        partsize:   uint32 = 128
        partcrc:    uint32
        filler:     array[420,uint8]

    GPTPart {.packed.} = object
        typeguid:   array[16,uint8]
        uniqueguid: RandomGUID
        firstlba64: uint64 = 0
        lastlba64:  uint64 = 0
        attributes: uint64 = 0
        name:       array[72,uint8]

    GPTSector {.packed.} = array[4,GPTPart]

proc createRandomGUID(): RandomGUID =

    result = RandomGUID()
    result.rand1 = rand(uint32)
    result.rand3 = rand(uint32)
    result.rand2 = rand(uint16)
    result.rand4 = rand(uint16)

const GPTmaxPartNum = 128  # for compatibility with EFI spec
const GPTpartSects  = GPTmaxPartNum div 4

proc createGPT(unit: int, parts: var openArray[Partition], diskSize: int, byteswap: bool) =

    # locations of partition entries (primary and backup)
    let parttable1 = 2
    let parttable2 = diskSize - GPTpartSects - 1

    var partCrc32: TCrc32
    initCrc32()
    for k in 0..GPTpartSects-1:
        var ent: GPTSector
        for l in 0..3:
            let idx = 4*k+l
            # fill partition data
            if idx < parts.len:
                ent[l].uniqueguid = createRandomGUID()
                ent[l].typeguid = FAT16GUID
                ent[l].firstlba64 = uint64(parts[idx].start)
                ent[l].lastlba64 = uint64(parts[idx].start + parts[idx].length - 1) # sector number is inclusive!
                littleEndian64(addr ent[l].firstlba64, addr ent[l].firstlba64)
                littleEndian64(addr ent[l].lastlba64, addr ent[l].lastlba64)
            partCrc32 = calcCrc32(cast[array[sizeOf(GPTPart),uint8]](ent[l]))

        diskWrite(unit, parttable1+k, cast[Sector](ent), byteswap)
        diskWrite(unit, parttable2+k, cast[Sector](ent), byteswap)

    var g = GPTHeader()

    g.headersize = uint32(offsetOf(GPTHeader, filler))
    g.curlba64 = uint64(1)
    g.backlba64 = uint64(diskSize - 1)
    g.firstlba64 = uint64(parttable1 + GPTpartSects)
    g.lastlba64 = uint64(parttable2 - 1)
    g.partlba64 = uint64(parttable1)
    g.partnum = uint32(GPTmaxPartNum)
    g.partcrc = uint32(partCrc32)
    g.diskguid = createRandomGUID()

    littleEndian32(addr g.headersize, addr g.headersize)
    littleEndian32(addr g.partnum, addr g.partnum)
    littleEndian32(addr g.partsize, addr g.partsize)
    littleEndian32(addr g.partcrc, addr g.partcrc)

    littleEndian64(addr g.curlba64, addr g.curlba64)
    littleEndian64(addr g.backlba64, addr g.backlba64)
    littleEndian64(addr g.firstlba64, addr g.firstlba64)
    littleEndian64(addr g.lastlba64, addr g.lastlba64)
    littleEndian64(addr g.partlba64, addr g.partlba64)

    # Main GPT header
    block:
        initCrc32()
        let headerCrc32 = calcCrc32(cast[array[SectSize,uint8]](g), offsetOf(g,filler))
        g.headercrc = uint32(headerCrc32)
        littleEndian32(addr g.headercrc, addr g.headercrc)
        diskWrite(unit, 1, cast[Sector](g), byteswap)

    # Backup GPT header
    block:
        initCrc32()
        g.headercrc = 0 # reset to 0 for CRC calculation
        swap(g.curlba64, g.backlba64)
        g.partlba64 = uint64(parttable2)
        littleEndian64(addr g.partlba64, addr g.partlba64)
        let headerCrc32 = calcCrc32(cast[array[SectSize,uint8]](g), offsetOf(g,filler))
        g.headercrc = uint32(headerCrc32)
        littleEndian32(addr g.headercrc, addr g.headercrc)
        diskWrite(unit, diskSize-1, cast[Sector](g), byteswap)

    # protective MBR
    var m = DOSMBR()
    fillDOSPart(m.parttable[0], start=1, length=diskSize-1, partID=mkPartID(DOSPart_Protective))
    makeMBRUnbootable(m)
    diskWrite(unit, 0, cast[Sector](m), byteswap)

### FAT16 FILE SYSTEM CODE ###

type
    FATBoot {.packed.} = object
        bootjmp:    array[3,uint8] = [0xeb, 0x3c, 0x90]
        oemname:    array[8,char] = toArr("CHZPT5.0")
        bps:        uint16 = SectSize
        spc:        uint8
        reserved:   uint16 = 1
        numfat:     uint8 = 2
        numroot:    uint16 = 256
        numsect:    uint16 = 0
        mediatype:  uint8 = 0xF8
        spf:        uint16
        spt:        uint16 = CHSSectorsPerTrack
        numhead:    uint16 = CHSNumberOfHeads
        hidden32:   uint32
        numsect32:  uint32 = 0
        disknum:    uint8 = 0x80
        dirty:      uint8 = 0
        extsig:     uint8 = 0x29
        volid32:    uint32
        volname:    array[11,char] = toArr("NO NAME    ")
        fstype:     array[8,char] = toArr("FAT16   ")
        filler:     array[448,uint8]
        magic:      array[2,uint8] = [0x55, 0xaa]

proc createFAT16(unit: int, part: Partition, tos: Option[TOSSupport], hdacsist: bool, byteswap: bool) =

    template partWrite(relativeSectNum: int, sectData: Sector) =
        diskWrite(unit, relativeSectNum, sectData, byteswap, some(part))
    template partZero(relativeSectNum: int, sectCount: int) =
        diskZero(unit, relativeSectNum, sectCount, some(part))

    # whether to create Atari-compatible file system
    let atari = tos.isSome()

    var b = FATBoot()

    # find the smallest cluster size that results in max amount of clusters
    var clustersize = 2
    let maxclusters = if atari:
                        (case tos.get():
                            of TOS100:
                                16382
                            of TOS104, TOS404:
                                32766
                        )
                      # to end up with less than 65536 sectors when HDACSIST calculates BPB
                      elif hdacsist: 32766
                      else: 65524 # according to MS FAT spec

    while part.length div clustersize > maxclusters:
        clustersize = clustersize shl 1

    # fill in sector and cluster size
    var logsec = 1
    if atari:
        # Atari style: larger logical sectors
        b.spc = 2
        logsec = clustersize div 2
        b.bps = uint16(logsec * SectSize)
    else:
        # MS-DOS style: larger sector-per-cluster number
        b.spc = uint8(clustersize)

    # fill in total number of sectors
    let partsect = part.length div logsec
    if partsect < 65536:
        b.numsect = uint16(partsect)
    else:
        b.numsect32 = uint32(partsect)

    # fill in hidden sectors (physical! sectors before partition start)
    b.hidden32 = uint32(part.start)

    # make sure root directory is always at least one logical sector
    if int(b.numroot) * 32 < int(b.bps):
        b.numroot = b.bps div 32

    # FAT size calculation in physical! sectors (formulas taken from MS FAT spec)
    let rootdirsect = ((int(b.numroot) * 32) + (SectSize - 1)) div SectSize
    let tmpval1 = part.length - int(b.reserved) - rootdirsect
    # + numfat is compensates for the fact that the FAT itself takes away sectors
    let tmpval2 = (256 * clustersize) + int(b.numfat)
    let fatsz = (tmpval1 + (tmpval2-1)) div tmpval2
    b.spf = uint16(fatsz)

    # fixup for Atari
    if atari:
        b.spf = uint16((fatsz + (logsec-1)) div logsec)

    # TODO: fill volume ID according to spec with creation date
    b.volid32 = rand(uint32)

    # safety check
    if not atari:
        doAssert(b.numfat == 2, "invalid number of FATs")
        doAssert((logsec == 1) and (int(b.bps) == 512), "invalid logical sector size")
        doAssert(clustersize <= 64, "invalid cluster size")
    else:
        doAssert(b.numfat == 2, "invalid number of FATs")
        doAssert(b.spc == 2, "invalid number of sectors per cluster")
        if tos.get() == TOS404:
            doAssert(logsec <= 32, "logical sector size too large")
        else:
            doAssert(logsec <= 16, "logical sector size too large")
        doAssert(b.numsect32 == 0, "Atari partition with more than 65535 log. sectors")
        doAssert(int(b.numroot) <= 1008, "root directory too large")

    # create FATs in physical sectors
    var fat: Sector
    let realfatsz = int(b.spf) * logsec
    let fat1start = int(b.reserved) * logsec
    let fat2start = fat1start + realfatsz
    var rootdirstart = fat2start # updated later!
    fat[0] = b.mediatype
    fat[1] = 0xff
    fat[2] = 0xff
    fat[3] = 0xff
    # zero out sectors until FAT start
    partZero(0, fat1start)
    # write FAT
    partWrite(fat1start, fat)
    partZero(fat1start+1, realfatsz-1)

    if b.numfat == 2:
        rootdirstart = fat2start + realfatsz
        partWrite(fat2start, fat)
        partZero(fat2start+1, realfatsz-1)

    # zero root directory
    partZero(rootdirstart, rootdirsect)

    # convert all fields to littleEndian
    littleEndian16(addr b.bps, addr b.bps)
    littleEndian16(addr b.reserved, addr b.reserved)
    littleEndian16(addr b.numroot, addr b.numroot)
    littleEndian16(addr b.numsect, addr b.numsect)
    littleEndian16(addr b.spf, addr b.spf)
    littleEndian16(addr b.spt, addr b.spt)
    littleEndian16(addr b.numhead, addr b.numhead)

    littleEndian32(addr b.hidden32, addr b.hidden32)
    littleEndian32(addr b.numsect32, addr b.numsect32)
    littleEndian32(addr b.volid32, addr b.volid32)

    # write boot sectors
    let s = cast[Sector](b)
    partWrite(0, s)


### FAT32 FILE SYSTEM CODE ###

const
    ## Taken from "Microsoft FAT Specification", August 30 2005
    ##
    ## FAT32 cluster size table. Includes entries for disks smaller than
    ## 512 MB, although typically only those for disks >= 512 MB are used.
    ##
    ## Use the first entry whose `diskSize` is >= the size of the disk.
    ## Requires BPB_RsvdSecCnt = 32 and BPB_NumFATs = 2. Other values may
    ## require changing the first entry, otherwise the cluster count may be
    ## too low for FAT32.
    DskTableFat32 = [
        (partSize: 66_600'u32, spc: 0'u8),   # up to 32.5 MB, 0 trips an error
        (532_480'u32,               1'u8),   # up to 260 MB, 0.5k cluster
        (16_777_216'u32,            8'u8),   # up to 8 GB,   4k cluster
        (33_554_432'u32,           16'u8),   # up to 16 GB,  8k cluster
        (67_108_864'u32,           32'u8),   # up to 32 GB,  16k cluster
        (0xFFFF_FFFF'u32,          64'u8)    # over 32 GB,   32k cluster
    ]

type
    FAT32Boot {.packed.} = object
        bootjmp:    array[3,uint8] = [0xeb, 0x58, 0x90]
        oemname:    array[8,char] = toArr("CHZPT5.0")
        bps:        uint16 = SectSize
        spc:        uint8 = 0
        reserved:   uint16 = 32
        numfat:     uint8 = 2
        numroot:    uint16 = 0
        numsect:    uint16 = 0
        mediatype:  uint8 = 0xF8
        spf:        uint16 = 0
        spt:        uint16 = CHSSectorsPerTrack
        numhead:    uint16 = CHSNumberOfHeads
        hidden32:   uint32
        numsect32:  uint32 = 0
        fat32sect:  uint32
        extflags:   uint16 = 0
        fsver:      uint16 = 0
        rootclus:   uint32 = 2
        fsinfo:     uint16 = 1
        bkbootsec:  uint16 = 6
        filler1:    array[12,uint8]
        disknum:    uint8 = 0x80
        dirty:      uint8 = 0
        extsig:     uint8 = 0x29
        volid32:    uint32
        volname:    array[11,char] = toArr("NO NAME    ")
        fstype:     array[8,char] = toArr("FAT32   ")
        filler2:    array[420,uint8]
        magic:      array[2,uint8] = [0x55, 0xaa]

    FAT32FsInfo {.packed.} = object
        leadsig:    uint32 = 0x41615252'u32
        filler1:    array[480,char]
        strucsig:   uint32 = 0x61417272'u32
        freecount:  uint32 = 0xFFFFFFFF'u32     # unknown
        nxtfree:    uint32 = 3                  # cluster 2 is root, 3 is free
        filler2:    array[12,char]
        trailsig:   uint32 = 0xAA550000'u32

proc createFAT32(unit: int, part: Partition, byteswap: bool) =

    template partWrite(relativeSectNum: int, sectData: Sector) =
        diskWrite(unit, relativeSectNum, sectData, byteswap, some(part))
    template partZero(relativeSectNum: int, sectCount: int) =
        diskZero(unit, relativeSectNum, sectCount, some(part))

    var b = FAT32Boot()
    var f = FAT32FsInfo()

    # find the cluster size from the table
    for entry in DskTableFat32:
        if uint32(part.length) <= entry.partSize:
            b.spc = entry.spc
            break

    doAssert(b.spc > 0, "partition too small for FAT32")

    # fill in total number of sectors
    b.numsect32 = uint32(part.length)

    # fill in hidden sectors (physical! sectors before partition start)
    b.hidden32 = uint32(part.start)

    # FAT size calculation in physical! sectors (formulas taken from MS FAT spec)
    let rootdirsect = 0 # in FAT32 root directory is like any other directory, not special
    let tmpval1 = part.length - int(b.reserved) - rootdirsect
    # + numfat is compensates for the fact that the FAT itself takes away sectors
    let tmpval2 = ((256 * int(b.spc)) + int(b.numfat)) div 2
    let fatsz = (tmpval1 + (tmpval2-1)) div tmpval2
    b.fat32sect = uint32(fatsz)

    # calculate total number of clusters
    let datasec = tmpval1 - int(b.numfat) * fatsz
    let numclus = datasec div int(b.spc)
    f.freecount = uint32(numclus - 1) # one cluster used for root dir

    # TODO: fill volume ID according to spec with creation date
    b.volid32 = rand(uint32)

    # create FATs in physical sectors
    var fat: Sector
    let realfatsz = int(b.fat32sect)
    let fat1start = int(b.reserved)
    let fat2start = fat1start + int(b.fat32sect)
    var rootdirstart = fat2start # updated later!
    # reserved cluster 0
    fat[0] = b.mediatype
    fat[1] = 0xff
    fat[2] = 0xff
    fat[3] = 0x0f
    # reserved cluster 1
    fat[4] = 0xff
    fat[5] = 0xff
    fat[6] = 0xff
    fat[7] = 0x0f
    # root directory cluster 2
    fat[8] = 0xff
    fat[9] = 0xff
    fat[10] = 0xff
    fat[11] = 0x0f
    # zero out sectors until FAT start
    partZero(0, fat1start)
    # write FAT
    partWrite(fat1start, fat)
    partZero(fat1start+1, realfatsz-1)

    if b.numfat == 2:
        rootdirstart = fat2start + realfatsz
        partWrite(fat2start, fat)
        partZero(fat2start+1, realfatsz-1)

    # zero root directory: one cluster
    partZero(rootdirstart, int(b.spc))

    # convert all fields to littleEndian
    littleEndian16(addr b.bps, addr b.bps)
    littleEndian16(addr b.reserved, addr b.reserved)
    littleEndian16(addr b.spt, addr b.spt)
    littleEndian16(addr b.numhead, addr b.numhead)
    littleEndian16(addr b.fsinfo, addr b.fsinfo)
    littleEndian16(addr b.bkbootsec, addr b.bkbootsec)

    littleEndian32(addr b.hidden32, addr b.hidden32)
    littleEndian32(addr b.numsect32, addr b.numsect32)
    littleEndian32(addr b.fat32sect, addr b.fat32sect)
    littleEndian32(addr b.rootclus, addr b.rootclus)
    littleEndian32(addr b.volid32, addr b.volid32)

    littleEndian32(addr f.leadsig, addr f.leadsig)
    littleEndian32(addr f.strucsig, addr f.strucsig)
    littleEndian32(addr f.freecount, addr f.freecount)
    littleEndian32(addr f.nxtfree, addr f.nxtfree)
    littleEndian32(addr f.trailsig, addr f.trailsig)

    # write fsinfo sectors
    let s2 = cast[Sector](f)
    partWrite(1, s2)
    partWrite(7, s2)

    # write boot sectors
    let s = cast[Sector](b)
    partWrite(0, s)
    partWrite(6, s)



### MAIN FUNCTION CODE ###

echo ProgramBanner & GitBanner
echo CopyrightBanner
echo ""

when defined(atari):
    # use XBIOS random generator to seed Nim random generator
    randomize(Random())
else:
    randomize()

# check if first command-line parameter is '-x'
# and enable expert mode accordingly
params = commandLineParams()
let expertmode = (params.len >= 1) and (params[0] == "-x")
if expertmode:
    params.delete(0)

when useDiskImage:

    #  Write to file
    if params.len < 1:
        let exename = splitPath(getAppFilename()).tail
        echo "Usage:"
        echo fmt"To use an existing image: {exename} [-x] disk_image.img"
        echo fmt"To create a new image:    {exename} [-x] disk_image.img size_in_MiB"
        echo "Optional argument -x enables expert mode."
        quit(1)

    if params.len == 1:
        if not fileExists(params[0]):
            echo fmt"Cannot open disk image file '{params[0]}'!"
            quit(1)

    if params.len > 1:
        if fileExists(params[0]):
            echo fmt"Disk image file '{params[0]}' already exists!"
            quit(1)

        # write to file
        var fileSize: int
        try:
            fileSize = parseInt(params[1]) * 1024*1024
        except ValueError:
            echo fmt"Illegal size '{params[1]}'!"
            quit(1)

        let tmpFile = open(params[0], mode = fmWrite)
        tmpFile.setFilePos(fileSize - SectSize)
        let numWritten = tmpFile.writeBuffer(addr zeroBuffer, SectSize)
        if numWritten != SectSize:
            raise newException(IOError, "could not write to file")
        tmpFile.close()

when not useDiskImage:
    # Check XHDI is available
    let xhdiver = XHGetVersion()
    if xhdiver < 0x110:
        echo "XHDI is required!"
        echo "XHDI is available, e.g., under EmuTOS PRG and ROMs sized 256k and above."
        echo "Press Enter to exit."
        discard readInputLine()
        quit(1)

var menu_disk: seq[MenuItem]
getAvailableDisks(menu_disk)

if menu_disk.len == 0:
    echo "No hard disks found!"
    echo "Press Enter to exit."
    discard readInputLine()
    quit(1)

let unitChoice = displayMenu("Select hard disk", menu_disk)
if unitChoice.isNone:
    quit(1)
let unit = unitChoice.get()

# menu and mapping must be in the same order!
let menu_mapping = [(TypeDOS, none(TOSSupport), false), # 0
                    (TypeAtari, some(TOS104), false),   # 1
                    (TypeAtari, some(TOS100), false),   # 2
                    (TypeAtari, some(TOS404), false),   # 3
                    (TypeGPT, none(TOSSupport), false), # 4
                    (TypeDOS, none(TOSSupport), true)]  # 5
var menu_type = @[MenuItem(val: 0, key: 'M', text: "MS-DOS", help: "Compatible with EmuTOS, Windows, Linux, macOS"),
                  MenuItem(val: 1, key: 'A', text: "Atari TOS >= 1.04", help: "Compatible with EmuTOS, Atari TOS 1.04 and above"),
                  MenuItem(val: 2, key: 'B', text: "Atari TOS >= 1.00", help: "Compatible with EmuTOS, Atari TOS (all versions)"),
                  MenuItem(val: 3, key: 'C', text: "Atari TOS >= 4.04", help: "Compatible with EmuTOS, Atari TOS 4.04 only")]

if expertmode:
    menu_type.add(MenuItem(val: 4, key: 'G', text: "GUID Partition Table (GPT)", help: "Compatible with EmuTOS 1.5 and above, Windows, Linux, macOS"))
    menu_type.add(MenuItem(val: 5, key: 'H', text: "HDACSIST", help: "Compatible with EmuTOS, HDACSIST driver, Windows, Linux, macOS"))

let partChoice = displayMenu("Select partition type", menu_type)
if partChoice.isNone:
    quit(1)

let (partType,tosType,hdAcsiST) = menu_mapping[partChoice.get()]

# under EmuTOS one can control byte-swapping by the disk driver during XHReadWrite
# ... so the byte-swapping is entirely under control of this program and one can
# ... ask the user (in case of IDE disks) if they like byte-swapping or not
var swapBytes = false
when not useDiskImage:
    let bus = unit div 8
    if isEmuTOS() and (partType != TypeAtari) and (bus == 2): # IDE bus
        let menu_swap =  [MenuItem(val: int(true), key: 'Y', text: "Activate byte swapping", help: "On 'dumb' IDE interfaces, this facilitates data exchange"),
                          MenuItem(val: int(false), key: 'N', text: "Deactivate byte swapping", help: "Recommended for best performance")]
        let swapChoice = displayMenu("IDE byte-swapping", menu_swap)
        if swapChoice.isNone:
            quit(1)
        swapBytes = bool(swapChoice.get())

let numChoice = getNumber("Number of partitions", 1, 14)
if numChoice.isNone:
    quit(1)
let numPart = numChoice.get()

let diskName = getDiskName(unit).get()
let diskSize = getDiskSize(unit)

# Ask the user for partition sizes
# MBR takes one sector, GPT takes 1 sector for MBR, one for GPT header, 32 for partition table
var startPart = (if partType == TypeGPT: 2+GPTpartSects else: 1)
if hdAcsiST:
    startPart = 128     # allow room for driver installation

# backup GPT takes 1 sector for header, 32 for partition table
let endPart   = (if partType == TypeGPT: diskSize-GPTpartSects-1 else: diskSize) # non-inclusive!
var parts: seq[Partition]
for k in 1..numPart:
    const minSize = 5 # to avoid disks with less than 4085 clusters
    const partWords = ["1st","2nd","3rd"]
    let partWord = (if k <= 3: partWords[k-1] else: $k & "th")

    var part = Partition()

    if expertmode and not hdAcsiST:
        part.partID = getPartID("ID of " & partWord & " partition", t = partType)

    # maximum size for this partition
    var maxSize = ((endPart - startPart) div SectPerMiB) - (minSize * (numPart-k))

    # cap maximum size to FAT16 when the user did not enter a custom ID
    if part.partID.isNone:
        if (partType == TypeAtari) and (maxSize > maxSizeTOS[tosType.get()]):
            maxSize = maxSizeTOS[tosType.get()]
        if ((partType == TypeDOS) or (partType == TypeGPT)) and (maxSize > 2047):
            maxSize = 2047
        if hdAcsiST and (maxSize > 1023):   # otherwise the file system will have too many clusters
            maxSize = 1023

    let sizeChoice = getNumber("Size of " & partWord & " partition in MiB", if isFAT32(part.partID): 33 else: minSize, maxSize)
    if sizeChoice.isNone:
        quit(1)
    var sizeSect = sizeChoice.get() * SectPerMiB

    if (partType == TypeAtari) and (sizeChoice.get() == maxSizeTOS[tosType.get()]):
        # a TOS partition can have max. 64 sectors per cluster
        # need to subtract two clusters to reach the absolute maximum size
        sizeSect = sizeSect - 128

    part.start = startPart
    part.length = sizeSect

    parts.add(part)
    startPart = startPart + sizeSect

# Ask the user to confirm partition creation
let menu_confirm =  [MenuItem(val: int(true), key: 'Y', text: "Partition: " & diskName, help: "This deletes the existing disk content!"),
                     MenuItem(val: int(false), key: 'N', text: "Discard changes and exit program")]
let confirmChoice = displayMenu("Confirm disk partitioning", menu_confirm, implicitquit = false)
if confirmChoice.isNone or not bool(confirmChoice.get()):
    quit(0)

stdout.write "Partitioning disk... "
stdout.flushFile()

# Partiton the disk and create file systems
if partType != TypeGPT:
    createMBR(unit, parts, diskSize, tosType, swapBytes)
else:
    createGPT(unit, parts, diskSize, swapBytes)
for k, part in parts.pairs:
    if part.partID.isNone:
        createFAT16(unit, part, tosType, hdAcsiST, swapBytes)
    elif isFAT32(part.partID):
        createFAT32(unit, part, swapBytes)
    else:
        echo fmt"Not initializing custom partition #{k+1} (ID: {part.partID.get()})"

echo "done!"

when not useDiskImage:
    echo "*** Reboot your system NOW! ***"
    discard readInputLine()
