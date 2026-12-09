import Foundation

/// A movie of one frame of 640×360, flat grey, in H.264. The bytes are synthetic: `ffmpeg`
/// made them from its `color` source, and they hold no recording. The command was
/// `ffmpeg -f lavfi -i color=c=gray:s=640x360 -frames:v 1 -c:v libx264 -pix_fmt yuv420p`
/// `-bsf:v filter_units=remove_types=6 -movflags +faststart -bitexact -fflags +bitexact`.
enum MovieFixture {
    /// The file.
    static let oneFrame =
        Data(
            base64Encoded: ""
                + "AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAALzbW9vdgAAAGxtdmhkAAAAAAAA"
                + "AAAAAAAAAAAD6AAAACgAAQAAAQAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAA"
                + "AAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAkJ0cmFrAAAAXHRr"
                + "aGQAAAADAAAAAAAAAAAAAAABAAAAAAAAACgAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAA"
                + "AAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAoAAAAFoAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAA"
                + "AAEAAAAoAAAAAAABAAAAAAG6bWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAAAyAAAAAgBVxAAA"
                + "AAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRlb0hhbmRsZXIAAAABZW1pbmYA"
                + "AAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAA"
                + "AQAAASVzdGJsAAAAwXN0c2QAAAAAAAAAAQAAALFhdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAA"
                + "AAAAAoABaABIAAAASAAAAAAAAAABDExhdmMgbGlieDI2NAAAAAAAAAAAAAAAAAAAAAAAAAAA"
                + "GP//AAAAN2F2Y0MBZAAe/+EAGmdkAB6s2UCgL/lwEQAAAwABAAADADIPFi2WAQAGaOvjyyLA"
                + "/fj4AAAAABBwYXNwAAAAAQAAAAEAAAAUYnRydAAAAAAAAEZQAAAAAAAAABhzdHRzAAAAAAAA"
                + "AAEAAAABAAACAAAAABxzdHNjAAAAAAAAAAEAAAABAAAAAQAAAAEAAAAUc3RzegAAAAAAAABa"
                + "AAAAAQAAABRzdGNvAAAAAAAAAAEAAAMjAAAAPXVkdGEAAAA1bWV0YQAAAAAAAAAhaGRscgAA"
                + "AAAAAAAAbWRpcmFwcGwAAAAAAAAAAAAAAAAIaWxzdAAAAAhmcmVlAAAAYm1kYXQAAABWZYiE"
                + "ACv//vZzfCVyWON5kvcsvy6Ely/YgwfWgAAAAwAAAwAAgH6W965jEt8pAAADAE7AEcBog7Qr"
                + "oi4hAjgzxLCFDpGUAAADAAADAAADAAADAAADAfs=") ?? Data()
}
